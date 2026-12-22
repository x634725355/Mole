package main

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"sync/atomic"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func (m *model) scheduleOverviewScans() tea.Cmd {
	if !m.inOverviewMode() {
		return nil
	}
	availableSlots := maxConcurrentOverview - len(m.overviewScanningSet)
	if availableSlots <= 0 {
		m.overviewScanning = true
		return nil
	}

	var pendingIndices []int
	for i, entry := range m.entries {
		if entry.Size < 0 && m.overviewScanningSet[entry.Path] == nil {
			pendingIndices = append(pendingIndices, i)
			if len(pendingIndices) >= availableSlots {
				break
			}
		}
	}

	if len(pendingIndices) == 0 {
		m.overviewScanning = len(m.overviewScanningSet) > 0
		if !hasPendingOverviewEntries(m.entries) {
			m.sortOverviewEntriesBySize()
			m.status = "就绪"
		}
		return nil
	}

	var cmds []tea.Cmd
	for _, idx := range pendingIndices {
		entry := m.entries[idx]
		ctx, cancel := context.WithCancel(context.Background())
		publication := newScanPublication(ctx, cancel)
		if m.overviewScanningSet == nil {
			m.overviewScanningSet = make(map[string]*scanPublication)
		}
		m.overviewScanningSet[entry.Path] = publication
		cmd := scanOverviewPathCmd(entry.Path, idx, publication)
		cmds = append(cmds, cmd)
	}

	m.overviewScanning = true
	remaining := 0
	for _, e := range m.entries {
		if e.Size < 0 {
			remaining++
		}
	}
	if len(pendingIndices) > 0 {
		firstEntry := m.entries[pendingIndices[0]]
		if len(pendingIndices) == 1 {
			m.status = fmt.Sprintf("正在扫描 %s...，剩余 %d", firstEntry.Name, remaining)
		} else {
			m.status = fmt.Sprintf("正在扫描 %d 个目录...，剩余 %d", len(pendingIndices), remaining)
		}
	}

	cmds = append(cmds, m.startTick())
	return tea.Batch(cmds...)
}

func (m model) Init() tea.Cmd {
	// Init receives a copy. Start work through Update so the running model
	// retains the tick guard before any scan completion can refill the queue.
	return func() tea.Msg {
		return initializeMsg{}
	}
}

func (m *model) scanCmd(path string) tea.Cmd {
	m.cancelLiveScan()
	id := nextLiveScanID.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	publication := newScanPublication(ctx, cancel)
	// Register before dispatch so refresh and navigation can invalidate even
	// a command whose initial directory enumeration has not returned yet.
	m.liveScanID = id
	m.liveScanCancel = publication.cancel
	return startLiveScanCmd(id, path, publication, m.filesScanned, m.dirsScanned, m.bytesScanned, m.currentPath)
}

func tickCmd() tea.Cmd {
	return tea.Tick(uiTickInterval, func(t time.Time) tea.Msg {
		return tickMsg(t)
	})
}

// startTick arms the animation loop only when none is running. Each loop
// re-arms itself while work remains, so a second one would double the
// spinner speed. Every scan, navigation, and deletion entry point shares
// this guard, including overview refills before the first tick arrives.
func (m *model) startTick() tea.Cmd {
	if m.tickRunning {
		return nil
	}
	m.tickRunning = true
	return tickCmd()
}

func (m *model) cancelLiveScan() {
	if m.liveScanCancel != nil {
		m.liveScanCancel()
	}
	m.liveScanID = 0
	m.liveScanCancel = nil
	m.liveScanEvents = nil
	m.liveScanningPaths = nil
	m.liveEntryIndex = nil
	m.liveEntriesDirty = false
	m.autoSortLiveEntries = false
}

func (m model) isCurrentLiveScan(id int64, path string) bool {
	return id != 0 && id == m.liveScanID && path == m.path && m.liveScanEvents != nil
}

func (m *model) noteLiveCursorMove() {
	if m.scanning && !m.showLargeFiles && m.liveSortMode == liveSortFreezeOnMove {
		m.autoSortLiveEntries = false
	}
}

func (m *model) applyLiveChildProgress(entry dirEntry) {
	m.applyLiveChildSize(entry, false, scanResult{})
}

func (m *model) applyLiveChildUpdate(entry dirEntry, result scanResult) {
	m.applyLiveChildSize(entry, true, result)
}

func (m *model) ensureLiveEntryBacking() {
	if m.entriesAll == nil {
		m.entriesAll = slices.Clone(m.entries)
	}
}

func (m *model) applyLiveChildSize(entry dirEntry, complete bool, result scanResult) {
	if complete && entry.State != scanComplete {
		m.scanState = scanPartial
	}
	if complete && m.liveScanningPaths != nil {
		delete(m.liveScanningPaths, entry.Path)
	}

	m.ensureLiveEntryBacking()
	if m.liveEntryIndex == nil {
		m.liveEntryIndex = make(map[string]int, len(m.entriesAll))
		for i := range m.entriesAll {
			m.liveEntryIndex[m.entriesAll[i].Path] = i
		}
	}
	previousSize := int64(-1)
	if i, found := m.liveEntryIndex[entry.Path]; found {
		previousSize = m.entriesAll[i].Size
		m.entriesAll[i] = entry
	} else {
		m.liveEntryIndex[entry.Path] = len(m.entriesAll)
		m.entriesAll = append(m.entriesAll, entry)
	}
	// The unfiltered view shares the backing rows, including after append.
	if m.entryFilter == "" {
		m.entries = m.entriesAll
	}

	m.totalSize += max(entry.Size, 0) - max(previousSize, 0)

	if complete && result.TotalFiles > 0 {
		m.totalFiles += result.TotalFiles
	}
	if complete && (len(result.Entries) > 0 || len(result.LargeFiles) > 0 || result.TotalSize > 0 || result.TotalFiles > 0) {
		childResult := result
		childResult.Entries = filterNonEmptyEntries(result.Entries)
		m.putCache(entry.Path, historyEntryFromScanResult(entry.Path, childResult, m.cache[entry.Path], true))
	}
	// Account for every result immediately; reorder and rebuild filtered rows
	// once per existing display tick, rather than once per child event.
	m.liveEntriesDirty = true
	m.clampEntrySelection()
	m.status = fmt.Sprintf("正在扫描 %s...", displayPath(m.path))
}

func (m *model) flushLiveEntryUpdates() {
	if !m.liveEntriesDirty {
		return
	}
	m.liveEntriesDirty = false
	if m.autoSortLiveEntries {
		m.sortLiveEntriesForActiveMode()
	} else {
		selectedPath := m.selectedEntryPath()
		m.applyEntryFilter()
		if selectedPath != "" {
			m.selectEntryPath(selectedPath)
		}
	}
}

func (m *model) finishLiveScan(result scanResult) {
	pinFirstRow := m.liveSortMode == liveSortFreezeOnMove && m.autoSortLiveEntries
	m.scanning = false
	m.liveScanID = 0
	m.liveScanCancel = nil
	m.liveScanEvents = nil
	m.liveScanningPaths = nil
	m.liveEntryIndex = nil
	m.liveEntriesDirty = false
	m.autoSortLiveEntries = false

	filteredEntries := filterNonEmptyEntries(result.Entries)
	result.Entries = filteredEntries
	selectedPath := m.selectedEntryPath()
	m.entriesAll = filteredEntries
	m.largeFilesAll = result.LargeFiles
	m.totalSize = result.TotalSize
	m.scanState = result.State
	m.scanTransient = result.transientFailure
	m.totalFiles = result.TotalFiles
	m.viewNeedsRefresh = false
	m.applyEntryFilter()
	m.applyLargeFilter()
	if pinFirstRow {
		m.selected = 0
		m.offset = 0
	} else if selectedPath != "" {
		m.selectEntryPath(selectedPath)
	}
	// A folder's full total is not what its overview row measures (Home leaves
	// out AppData, Old Downloads counts only old items), so it stays out of
	// overviewSizeCache.
	result.directory = m.directory
	m.putCache(m.path, historyEntryFromScanResult(m.path, result, m.cache[m.path], false))
	m.status = scanSummary(m.totalSize, m.scanState)
}

func (m *model) sortLiveEntriesForActiveMode() {
	m.ensureLiveEntryBacking()
	selectedPath := ""
	if m.liveSortMode == liveSortContinuous {
		selectedPath = m.selectedEntryPath()
	}
	sortDirEntriesBySize(m.entriesAll)
	m.liveEntryIndex = nil
	m.liveEntriesDirty = false
	m.applyEntryFilter()
	if m.liveSortMode == liveSortFreezeOnMove {
		m.selected = 0
		m.offset = 0
		return
	}
	if selectedPath == "" {
		return
	}
	m.selectEntryPath(selectedPath)
}

func (m model) selectedEntryPath() string {
	if len(m.entries) == 0 || m.selected < 0 || m.selected >= len(m.entries) {
		return ""
	}
	return m.entries[m.selected].Path
}

func (m *model) selectEntryPath(path string) {
	for i, entry := range m.entries {
		if entry.Path == path {
			m.selected = i
			break
		}
	}
	m.clampEntrySelection()
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case initializeMsg:
		var cmd tea.Cmd
		if m.inOverviewMode() {
			cmd = m.scheduleOverviewScans()
		} else {
			cmd = tea.Batch(m.scanCmd(m.path), m.startTick())
		}
		return m, cmd
	case tea.KeyMsg:
		return m.updateKey(msg)
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		m.clampEntrySelection()
		m.clampLargeSelection()
		return m, nil
	case deleteProgressMsg:
		if msg.done {
			m.deleting = false
			m.clearSelections()
			removedPaths := append([]string(nil), msg.removedPaths...)
			if msg.err == nil && msg.path != "" {
				removedPaths = append(removedPaths, msg.path)
			}
			for _, removedPath := range removedPaths {
				m.removePathFromView(removedPath)
			}

			m.deleteNotice = ""
			switch {
			case msg.err == nil:
				m.status = fmt.Sprintf("已将 %d 项移到回收站", msg.count)
			case len(removedPaths) > 0:
				m.status = fmt.Sprintf("已将 %d 项移到回收站，部分失败: %v", msg.count, msg.err)
			default:
				m.status = fmt.Sprintf("移到回收站失败: %v", msg.err)
			}
			if msg.err != nil {
				// The automatic rescan replaces status with its progress and total.
				m.deleteNotice = m.status
				m.clampEntrySelection()
				m.clampLargeSelection()
			}

			if len(removedPaths) > 0 {
				// m.path is an ancestor of every removed path, so this also
				// covers the current view.
				m.cancelLiveScan()
				m.cancelOverviewScans(removedPaths)

				// Selective invalidation: only views whose size the delete
				// changed need a refresh.
				for path, entry := range m.cache {
					if pathTouchesRemoved(path, removedPaths) {
						entry.NeedsRefresh = true
						m.cache[path] = entry
					}
				}
				for path := range m.overviewSizeCache {
					if pathTouchesRemoved(path, removedPaths) {
						delete(m.overviewSizeCache, path)
					}
				}
				for i := range m.history {
					if !pathIsWithin(m.path, m.history[i].Path) {
						continue
					}
					m.history[i].NeedsRefresh = true
					if m.history[i].IsOverview {
						markRemovedOverviewRowsPending(m.history[i].Entries, removedPaths)
					}
				}

				m.scanning = true
				atomic.StoreInt64(m.filesScanned, 0)
				atomic.StoreInt64(m.dirsScanned, 0)
				atomic.StoreInt64(m.bytesScanned, 0)
				if m.currentPath != nil {
					m.currentPath.Store("")
				}
				cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
				return m, cmd
			}
		}
		return m, nil
	case liveScanStartMsg:
		if msg.id != m.liveScanID || msg.path != m.path {
			if msg.cancel != nil {
				msg.cancel()
			}
			return m, nil
		}
		if msg.err != nil {
			m.cancelLiveScan()
			m.scanning = false
			m.invalidateCacheTree(m.path)
			m.clearListing()
			m.scanState = scanUnavailable
			m.status = fmt.Sprintf("扫描失败: %v", msg.err)
			return m, nil
		}
		m.liveScanID = msg.id
		m.directory = msg.directory
		m.liveScanCancel = msg.cancel
		m.liveScanEvents = msg.events
		m.liveScanningPaths = make(map[string]bool, len(msg.scanningPaths))
		for _, path := range msg.scanningPaths {
			m.liveScanningPaths[path] = true
		}
		m.autoSortLiveEntries = true
		selectedPath := ""
		if m.liveSortMode == liveSortContinuous {
			selectedPath = m.selectedEntryPath()
		}
		m.entriesAll = slices.Clone(msg.entries)
		m.largeFilesAll = slices.Clone(msg.largeFiles)
		m.totalSize = msg.totalSize
		m.scanState = msg.state
		m.totalFiles = msg.totalFiles
		m.viewNeedsRefresh = false
		m.scanning = true
		m.status = fmt.Sprintf("正在扫描 %s...", displayPath(m.path))
		m.sortLiveEntriesForActiveMode()
		m.applyLargeFilter()
		if selectedPath != "" {
			m.selectEntryPath(selectedPath)
		}
		m.clampEntrySelection()
		return m, waitLiveScanEventCmd(msg.events)
	case liveScanEventMsg:
		if !m.isCurrentLiveScan(msg.id, msg.path) {
			return m, nil
		}
		switch msg.kind {
		case liveScanChildProgress:
			m.applyLiveChildProgress(msg.entry)
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		case liveScanChildDone:
			m.applyLiveChildUpdate(msg.entry, msg.result)
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		case liveScanComplete:
			m.finishLiveScan(msg.result)
			return m, nil
		case liveScanFailed:
			m.applyLiveChildUpdate(msg.entry, scanResult{State: scanUnavailable})
			m.status = fmt.Sprintf("扫描失败: %v", msg.err)
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		default:
			return m, waitLiveScanEventCmd(m.liveScanEvents)
		}
	case overviewSizeMsg:
		if m.overviewScanningSet[msg.Path] != msg.publication {
			return m, nil
		}
		delete(m.overviewScanningSet, msg.Path)

		if msg.Err == nil {
			if m.overviewSizeCache == nil {
				m.overviewSizeCache = make(map[string]int64)
			}
			m.overviewSizeCache[msg.Path] = msg.Size
		}

		if m.inOverviewMode() {
			name := filepath.Base(msg.Path)
			for i := range m.entries {
				if m.entries[i].Path == msg.Path {
					if m.entries[i].Name != "" {
						name = m.entries[i].Name
					}
					m.entries[i].Size = msg.Size
					m.entries[i].State = measurementState(msg.Size, msg.Err)
					break
				}
			}
			m.totalSize = sumKnownEntrySizes(m.entries)
			m.scanState = entryScanState(m.entries)

			if msg.Err != nil {
				label := "无法获取大小"
				if msg.Size > 0 {
					label = "部分大小"
				}
				m.status = fmt.Sprintf("%s: %s (%s)", label, name, measurementErrorReason(msg.Err))
			}

			cmd := m.scheduleOverviewScans()
			return m, cmd
		}
		return m, nil
	case tickMsg:
		m.flushLiveEntryUpdates()
		hasPending := false
		if m.inOverviewMode() {
			for _, entry := range m.entries {
				if entry.Size < 0 {
					hasPending = true
					break
				}
			}
		}
		if m.scanning || m.deleting || (m.inOverviewMode() && (m.overviewScanning || hasPending)) {
			m.spinner = (m.spinner + 1) % len(spinnerFrames)
			if m.deleting && m.deleteCount != nil {
				count := atomic.LoadInt64(m.deleteCount)
				if count > 0 {
					m.status = fmt.Sprintf("正在移到回收站... %s 项", formatNumber(count))
				}
			}
			m.tickRunning = true
			return m, tickCmd()
		}
		m.tickRunning = false
		return m, nil
	default:
		return m, nil
	}
}

func (m *model) clearSelections() {
	m.multiSelected = make(map[string]bool)
	m.largeMultiSelected = make(map[string]bool)
}

func (m *model) clearListing() {
	m.directory = nil
	m.entries, m.entriesAll = nil, nil
	m.largeFiles, m.largeFilesAll = nil, nil
	m.totalSize, m.totalFiles, m.lastTotalFiles = 0, 0, 0
	m.selected, m.offset, m.largeSelected, m.largeOffset = 0, 0, 0, 0
	m.showLargeFiles, m.viewNeedsRefresh, m.scanTransient = false, false, false
	m.scanState = scanComplete
	m.resetEntryFilter()
	m.resetLargeFilter()
	m.clearSelections()
	m.deleteConfirm, m.deleteTarget, m.deletePaths = false, nil, nil
}

// Resolve both the prompt and Enter against the active, filtered listing.
// A stale multi-selection must never fall back to the row under the cursor.
func (m *model) visibleDeleteTargets() (*dirEntry, []string) {
	if m.scanning || m.inOverviewMode() {
		return nil, nil
	}
	selected := m.multiSelected
	if m.showLargeFiles {
		selected = m.largeMultiSelected
	}
	if len(selected) == 0 {
		var target dirEntry
		switch {
		case m.showLargeFiles && m.largeSelected >= 0 && m.largeSelected < len(m.largeFiles):
			file := m.largeFiles[m.largeSelected]
			target = dirEntry{Name: file.Name, Path: file.Path, Size: file.Size}
		case !m.showLargeFiles && m.selected >= 0 && m.selected < len(m.entries):
			target = m.entries[m.selected]
			if target.State == scanUnavailable {
				m.status = fmt.Sprintf("无法将 %s 移到回收站，大小未知", target.Name)
				return nil, nil
			}
		default:
			return nil, nil
		}
		return &target, []string{target.Path}
	}

	var first *dirEntry
	paths := make([]string, 0, len(selected))
	if m.showLargeFiles {
		for _, file := range m.largeFiles {
			if selected[file.Path] {
				if first == nil {
					first = &dirEntry{Name: file.Name, Path: file.Path, Size: file.Size}
				}
				paths = append(paths, file.Path)
			}
		}
	} else {
		for i, entry := range m.entries {
			if selected[entry.Path] && entry.State != scanUnavailable {
				if first == nil {
					first = &m.entries[i]
				}
				paths = append(paths, entry.Path)
			}
		}
	}
	if len(paths) != len(selected) {
		visible := make(map[string]bool, len(paths))
		for _, path := range paths {
			visible[path] = true
		}
		if m.showLargeFiles {
			m.largeMultiSelected = visible
		} else {
			m.multiSelected = visible
		}
	}
	return first, paths
}

func (m model) updateKey(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	// The busy view hides navigation and confirmation. Do not let queued keys
	// move its selection or dispatch another deletion behind that view.
	if m.deleting {
		switch msg.String() {
		case "q", "Q", "ctrl+c":
			return m, tea.Quit
		default:
			return m, nil
		}
	}
	// Delete confirm flow.
	if m.deleteConfirm {
		switch msg.String() {
		case "enter":
			target, pathsToDelete := m.visibleDeleteTargets()
			m.deleteConfirm = false
			confirmed := m.deleteTarget != nil && target != nil && target.Path == m.deleteTarget.Path &&
				slices.Equal(pathsToDelete, m.deletePaths)
			m.deleteTarget, m.deletePaths = nil, nil
			if !confirmed {
				m.status = "选择已变化，移动已取消"
				return m, nil
			}
			m.deleting = true
			var deleteCount int64
			m.deleteCount = &deleteCount
			sizes := m.deleteSizeLabels(pathsToDelete)
			if len(pathsToDelete) == 1 {
				targetPath := pathsToDelete[0]
				m.status = fmt.Sprintf("正在将 %s 移到回收站...", filepath.Base(targetPath))
				cmd := tea.Batch(deletePathCmd(targetPath, sizes[targetPath], m.deleteCount), m.startTick())
				return m, cmd
			}

			m.status = fmt.Sprintf("正在将 %d 项移到回收站...", len(pathsToDelete))
			cmd := tea.Batch(deleteMultiplePathsCmd(pathsToDelete, sizes, m.deleteCount), m.startTick())
			return m, cmd
		case "esc", "q":
			m.status = "已取消"
			m.deleteConfirm = false
			m.deleteTarget, m.deletePaths = nil, nil
			return m, nil
		case "ctrl+c":
			return m, tea.Quit
		default:
			return m, nil
		}
	}

	// Filter prompts swallow all keys while the user types a query.
	if m.largeFiltering {
		return m.updateLargeFilterInput(msg)
	}
	if m.entryFiltering {
		return m.updateEntryFilterInput(msg)
	}

	switch msg.String() {
	case "q", "Q", "ctrl+c":
		return m, tea.Quit
	case "esc":
		if m.showLargeFiles {
			if len(m.largeMultiSelected) > 0 {
				m.largeMultiSelected = make(map[string]bool)
				m.status = scanSummary(m.totalSize, m.scanState)
				return m, nil
			}
			if m.largeFilter != "" {
				m.resetLargeFilter()
				m.clampLargeSelection()
				m.status = scanSummary(m.totalSize, m.scanState)
				return m, nil
			}
			m.showLargeFiles = false
			return m, nil
		}
		if len(m.multiSelected) > 0 {
			m.multiSelected = make(map[string]bool)
			m.status = scanSummary(m.totalSize, m.scanState)
			return m, nil
		}
		if m.entryFilter != "" {
			m.resetEntryFilter()
			m.clampEntrySelection()
			m.status = scanSummary(m.totalSize, m.scanState)
			return m, nil
		}
		return m.goBack()
	case "up", "k", "K":
		if m.showLargeFiles {
			if m.largeSelected > 0 {
				m.largeSelected--
				m.clampLargeSelection()
			}
		} else {
			m.moveEntrySelection(-1)
		}
	case "down", "j", "J":
		if m.showLargeFiles {
			if m.largeSelected < len(m.largeFiles)-1 {
				m.largeSelected++
				m.clampLargeSelection()
			}
		} else {
			m.moveEntrySelection(1)
		}
	case "pgup", "pgdown":
		direction := 1
		if msg.Type == tea.KeyPgUp {
			direction = -1
		}
		rows := max(m.listViewport(m.showLargeFiles)/2, 1)
		if m.showLargeFiles {
			m.largeSelected += direction * rows
			m.clampLargeSelection()
		} else {
			for range rows {
				m.moveEntrySelection(direction)
			}
		}
	case "enter", "right", "l", "L":
		if m.showLargeFiles {
			return m, nil
		}
		return m.enterSelectedDir()
	case "b", "left", "h", "B", "H", "backspace":
		if m.showLargeFiles {
			m.showLargeFiles = false
			m.clearSelections()
			m.resetLargeFilter()
			m.status = scanSummary(m.totalSize, m.scanState)
			return m, nil
		}
		return m.goBack()
	case "r", "R":
		m.deleteNotice = ""
		m.cancelLiveScan()
		m.clearSelections()

		if m.inOverviewMode() {
			m.cancelOverviewScans(nil)
			m.cache = make(map[string]historyEntry)
			m.overviewSizeCache = make(map[string]int64)
			m.overviewScanningSet = make(map[string]*scanPublication)
			m.hydrateOverviewEntries() // Reset sizes to pending
			m.selected = 0
			m.offset = 0

			for i := range m.entries {
				m.entries[i].Size = -1
			}
			m.totalSize = 0

			m.status = "正在刷新..."
			m.overviewScanning = true
			cmd := tea.Batch(m.scheduleOverviewScans(), m.startTick())
			return m, cmd
		}

		m.cancelOverviewScans([]string{m.path})
		m.invalidateCacheTree(m.path)
		for i := range m.history {
			if m.history[i].IsOverview {
				markRemovedOverviewRowsPending(m.history[i].Entries, []string{m.path})
			}
		}
		m.status = "正在刷新..."
		m.scanning = true
		if m.totalFiles > 0 {
			m.lastTotalFiles = m.totalFiles
		}
		atomic.StoreInt64(m.filesScanned, 0)
		atomic.StoreInt64(m.dirsScanned, 0)
		atomic.StoreInt64(m.bytesScanned, 0)
		if m.currentPath != nil {
			m.currentPath.Store("")
		}
		cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
		return m, cmd
	case "t", "T":
		if m.scanning {
			m.status = "扫描完成后才能查看大文件"
			return m, nil
		}
		if !m.inOverviewMode() {
			m.showLargeFiles = !m.showLargeFiles
			m.clearSelections()
			m.resetLargeFilter()
			m.resetEntryFilter()
			if m.showLargeFiles {
				m.largeSelected = 0
				m.largeOffset = 0
			}
			m.status = scanSummary(m.totalSize, m.scanState)
		}
	case "/":
		if m.inOverviewMode() {
			break
		}
		if m.showLargeFiles {
			if len(m.largeFilesAll) > 0 {
				m.largeFiltering = true
				m.status = "筛选: 输入以匹配，Enter 应用，Esc 清除"
			}
		} else if len(m.entriesAll) > 0 {
			m.entryFiltering = true
			m.status = "筛选: 输入以匹配，Enter 应用，Esc 清除"
		}
	case "s", "S":
		if m.scanning && !m.inOverviewMode() {
			m.liveSortMode = nextLiveSortMode(m.liveSortMode)
			m.autoSortLiveEntries = m.liveSortMode == liveSortContinuous
			if m.autoSortLiveEntries {
				m.sortLiveEntriesForActiveMode()
			}
			m.status = fmt.Sprintf("实时排序: %s", liveSortModeLabel(m.liveSortMode))
		}
	case "o", "O":
		// Open selected entries (multi-select aware).
		const maxBatchOpen = 20
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 {
				if len(m.largeMultiSelected) > 0 {
					count := len(m.largeMultiSelected)
					if count > maxBatchOpen {
						m.status = fmt.Sprintf("打开项过多，最多 %d，已选 %d", maxBatchOpen, count)
						return m, nil
					}
					for path := range m.largeMultiSelected {
						go func(p string) {
							_ = safeOpen(p, false)
						}(path)
					}
					m.status = fmt.Sprintf("正在打开 %d 项...", count)
				} else {
					selected := m.largeFiles[m.largeSelected]
					go func(path string) {
						_ = safeOpen(path, false)
					}(selected.Path)
					m.status = fmt.Sprintf("正在打开 %s...", selected.Name)
				}
			}
		} else if len(m.entries) > 0 {
			if len(m.multiSelected) > 0 {
				count := len(m.multiSelected)
				if count > maxBatchOpen {
					m.status = fmt.Sprintf("打开项过多，最多 %d，已选 %d", maxBatchOpen, count)
					return m, nil
				}
				for path := range m.multiSelected {
					go func(p string) {
						_ = safeOpen(p, false)
					}(path)
				}
				m.status = fmt.Sprintf("正在打开 %d 项...", count)
			} else {
				selected := m.entries[m.selected]
				go func(path string) {
					_ = safeOpen(path, false)
				}(selected.Path)
				m.status = fmt.Sprintf("正在打开 %s...", selected.Name)
			}
		}
	case "f", "F":
		// Reveal in Explorer (multi-select aware).
		const maxBatchReveal = 20
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 {
				if len(m.largeMultiSelected) > 0 {
					count := len(m.largeMultiSelected)
					if count > maxBatchReveal {
						m.status = fmt.Sprintf("显示项过多，最多 %d，已选 %d", maxBatchReveal, count)
						return m, nil
					}
					for path := range m.largeMultiSelected {
						go func(p string) {
							_ = safeOpen(p, true)
						}(path)
					}
					m.status = fmt.Sprintf("正在资源管理器中显示 %d 项...", count)
				} else {
					selected := m.largeFiles[m.largeSelected]
					go func(path string) {
						_ = safeOpen(path, true)
					}(selected.Path)
					m.status = fmt.Sprintf("正在资源管理器中显示 %s...", selected.Name)
				}
			}
		} else if len(m.entries) > 0 {
			if len(m.multiSelected) > 0 {
				count := len(m.multiSelected)
				if count > maxBatchReveal {
					m.status = fmt.Sprintf("显示项过多，最多 %d，已选 %d", maxBatchReveal, count)
					return m, nil
				}
				for path := range m.multiSelected {
					go func(p string) {
						_ = safeOpen(p, true)
					}(path)
				}
				m.status = fmt.Sprintf("正在资源管理器中显示 %d 项...", count)
			} else {
				selected := m.entries[m.selected]
				go func(path string) {
					_ = safeOpen(path, true)
				}(selected.Path)
				m.status = fmt.Sprintf("正在资源管理器中显示 %s...", selected.Name)
			}
		}
	case "p", "P":
		// Open the file with its default app (single file only, no multi-select).
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 {
				selected := m.largeFiles[m.largeSelected]
				go func(path string) {
					_ = safePreview(path)
				}(selected.Path)
				m.status = fmt.Sprintf("正在预览 %s...", selected.Name)
			}
		} else if len(m.entries) > 0 {
			selected := m.entries[m.selected]
			if !selected.IsDir {
				go func(path string) {
					_ = safePreview(path)
				}(selected.Path)
				m.status = fmt.Sprintf("正在预览 %s...", selected.Name)
			}
		}
	case " ":
		if m.scanning {
			m.status = "扫描完成后才能选择"
			return m, nil
		}
		// Toggle multi-select (paths as keys).
		if m.showLargeFiles {
			if len(m.largeFiles) > 0 && m.largeSelected < len(m.largeFiles) {
				if m.largeMultiSelected == nil {
					m.largeMultiSelected = make(map[string]bool)
				}
				selectedPath := m.largeFiles[m.largeSelected].Path
				if m.largeMultiSelected[selectedPath] {
					delete(m.largeMultiSelected, selectedPath)
				} else {
					m.largeMultiSelected[selectedPath] = true
				}
				count := len(m.largeMultiSelected)
				if count > 0 {
					var totalSize int64
					for path := range m.largeMultiSelected {
						for _, file := range m.largeFiles {
							if file.Path == path {
								totalSize += file.Size
								break
							}
						}
					}
					m.status = fmt.Sprintf("已选 %d 项，%s", count, humanizeBytes(totalSize))
				} else {
					m.status = scanSummary(m.totalSize, m.scanState)
				}
			}
		} else if len(m.entries) > 0 && !m.inOverviewMode() && m.selected < len(m.entries) {
			if m.multiSelected == nil {
				m.multiSelected = make(map[string]bool)
			}
			selectedPath := m.entries[m.selected].Path
			if m.multiSelected[selectedPath] {
				delete(m.multiSelected, selectedPath)
			} else if m.entries[m.selected].State == scanUnavailable {
				// An unreadable entry has no known size to confirm against.
				m.status = fmt.Sprintf("无法选择 %s，大小未知", m.entries[m.selected].Name)
				return m, nil
			} else {
				m.multiSelected[selectedPath] = true
			}
			count := len(m.multiSelected)
			if count > 0 {
				size, state := m.selectedEntryMeasurement()
				m.status = fmt.Sprintf("已选 %d 项，%s", count, measuredSizeLabel(size, state))
			} else {
				m.status = scanSummary(m.totalSize, m.scanState)
			}
		}
	case "delete":
		if m.scanning {
			m.status = "扫描完成后才能移到回收站"
			return m, nil
		}
		m.deleteTarget, m.deletePaths = m.visibleDeleteTargets()
		m.deleteConfirm = m.deleteTarget != nil
		if m.deleteConfirm {
			m.deleteNotice = ""
		}
	}
	return m, nil
}

// updateLargeFilterInput handles keystrokes while the Top-files filter prompt
// is active. Typing edits the query and re-filters live; Enter applies and
// hands control back to navigation; Esc clears the filter entirely. Navigation
// and action keys are intentionally swallowed so they edit the query instead of
// moving the cursor or deleting files. Changing the query clears any
// multi-selection so an action can never touch a row hidden by the filter.
func (m model) updateLargeFilterInput(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch msg.Type {
	case tea.KeyCtrlC:
		return m, tea.Quit
	case tea.KeyEsc:
		m.resetLargeFilter()
		m.clampLargeSelection()
		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	case tea.KeyEnter:
		m.largeFiltering = false
		if m.largeFilter == "" {
			m.status = scanSummary(m.totalSize, m.scanState)
		} else {
			m.status = fmt.Sprintf("筛选 %q，%d 项匹配", m.largeFilter, len(m.largeFiles))
		}
		return m, nil
	case tea.KeyBackspace, tea.KeyDelete:
		if r := []rune(m.largeFilter); len(r) > 0 {
			m.largeFilter = string(r[:len(r)-1])
			m.largeMultiSelected = make(map[string]bool)
			m.applyLargeFilter()
		}
		return m, nil
	case tea.KeySpace:
		m.largeFilter += " "
		m.largeMultiSelected = make(map[string]bool)
		m.applyLargeFilter()
		return m, nil
	case tea.KeyRunes:
		m.largeFilter += string(msg.Runes)
		m.largeMultiSelected = make(map[string]bool)
		m.applyLargeFilter()
		return m, nil
	default:
		return m, nil
	}
}

// updateEntryFilterInput is the directory-view counterpart to
// updateLargeFilterInput: it edits the drill-down filter query live, applies on
// Enter, clears on Esc, and clears multi-selection on any query change so an
// action can never touch a row hidden by the filter.
func (m model) updateEntryFilterInput(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch msg.Type {
	case tea.KeyCtrlC:
		return m, tea.Quit
	case tea.KeyEsc:
		m.resetEntryFilter()
		m.clampEntrySelection()
		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	case tea.KeyEnter:
		m.entryFiltering = false
		if m.entryFilter == "" {
			m.status = scanSummary(m.totalSize, m.scanState)
		} else {
			m.status = fmt.Sprintf("筛选 %q，%d 项匹配", m.entryFilter, len(m.entries))
		}
		return m, nil
	case tea.KeyBackspace, tea.KeyDelete:
		if r := []rune(m.entryFilter); len(r) > 0 {
			m.entryFilter = string(r[:len(r)-1])
			m.multiSelected = make(map[string]bool)
			m.applyEntryFilter()
		}
		return m, nil
	case tea.KeySpace:
		m.entryFilter += " "
		m.multiSelected = make(map[string]bool)
		m.applyEntryFilter()
		return m, nil
	case tea.KeyRunes:
		m.entryFilter += string(msg.Runes)
		m.multiSelected = make(map[string]bool)
		m.applyEntryFilter()
		return m, nil
	default:
		return m, nil
	}
}

func (m model) goBack() (tea.Model, tea.Cmd) {
	m.deleteNotice = ""
	m.cancelLiveScan()
	m.clearSelections()
	if len(m.history) == 0 {
		if !m.inOverviewMode() {
			return m, m.switchToOverviewMode()
		}
		return m, tea.Quit
	}

	last := m.history[len(m.history)-1]
	m.history = m.history[:len(m.history)-1]
	if !last.IsOverview {
		same, unchanged := last.directoryState()
		if !same {
			m.invalidateCacheTree(last.Path)
			m.lastTotalFiles = 0
			last = historyEntry{Path: last.Path, NeedsRefresh: true}
		} else if !unchanged {
			// Keep the cursor and rows while refreshing the same folder.
			last.NeedsRefresh = true
		}
	}
	m.directory = last.directory
	m.path = last.Path
	m.selected = last.Selected
	m.offset = last.EntryOffset
	m.largeSelected = last.LargeSelected
	m.largeOffset = last.LargeOffset
	m.isOverview = last.IsOverview
	m.resetEntryFilter()
	m.resetLargeFilter()
	m.entriesAll = last.Entries
	m.entries = last.Entries
	m.largeFilesAll = last.LargeFiles
	m.largeFiles = last.LargeFiles
	m.totalSize = last.TotalSize
	m.scanState = last.State
	m.scanTransient = last.NeedsRefresh
	m.totalFiles = last.TotalFiles
	m.viewNeedsRefresh = last.NeedsRefresh
	m.clampEntrySelection()
	m.clampLargeSelection()
	if len(m.entries) == 0 {
		m.selected = 0
	} else if m.selected >= len(m.entries) {
		m.selected = len(m.entries) - 1
	}
	if m.selected < 0 {
		m.selected = 0
	}
	if m.inOverviewMode() {
		// The overview is measured row by row, never as one scan. Rows
		// a delete changed come back pending and are measured again here.
		m.scanning = false
		m.scanTransient = false
		m.viewNeedsRefresh = false
		if hasPendingOverviewEntries(m.entries) {
			m.totalSize = sumKnownEntrySizes(m.entries)
			m.scanState = entryScanState(m.entries)
			cmd := m.scheduleOverviewScans()
			if cmd == nil && m.overviewScanning {
				m.status = "正在检查系统文件夹..."
				cmd = m.startTick()
			}
			return m, cmd
		}
		m.status = scanSummary(m.totalSize, m.scanState)
		return m, nil
	}
	if last.NeedsRefresh {
		m.status = "正在扫描..."
		if last.directory != nil {
			m.status = fmt.Sprintf("已加载 %s 的缓存数据，正在刷新...", displayPath(m.path))
		}
		m.scanning = true
		if m.totalFiles > 0 {
			m.lastTotalFiles = m.totalFiles
		}
		atomic.StoreInt64(m.filesScanned, 0)
		atomic.StoreInt64(m.dirsScanned, 0)
		atomic.StoreInt64(m.bytesScanned, 0)
		if m.currentPath != nil {
			m.currentPath.Store("")
		}
		cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
		return m, cmd
	}
	m.status = scanSummary(m.totalSize, m.scanState)
	m.scanning = false
	return m, nil
}

func (m *model) switchToOverviewMode() tea.Cmd {
	m.cancelLiveScan()
	m.isOverview = true
	m.path = overviewPath
	m.scanning = false
	m.clearListing()
	m.hydrateOverviewEntries()
	cmd := m.scheduleOverviewScans()
	if cmd == nil {
		if m.overviewScanning {
			m.status = "正在检查系统文件夹..."
			return m.startTick()
		}
		m.status = "就绪"
		return nil
	}
	return tea.Batch(cmd, m.startTick())
}

func (m *model) cachedListing(path string) (historyEntry, bool) {
	entry, ok := m.getCache(path)
	if !ok {
		return historyEntry{}, false
	}
	if _, unchanged := entry.directoryState(); !unchanged {
		m.invalidateCacheTree(path)
		return historyEntry{}, false
	}
	return entry, true
}

func (m model) enterSelectedDir() (tea.Model, tea.Cmd) {
	if len(m.entries) == 0 {
		return m, nil
	}
	selected := m.entries[m.selected]
	if selected.IsDir {
		m.cancelLiveScan()
		m.deleteNotice = ""
		// Drilling in commits and drops any active directory filter so the parent
		// is snapshotted in full. Remap the selection onto the unfiltered list so
		// the entry we enter stays highlighted when we navigate back.
		if m.entryFilter != "" {
			for i := range m.entriesAll {
				if m.entriesAll[i].Path == selected.Path {
					m.selected = i
					break
				}
			}
		}
		m.resetEntryFilter()
		m.clampEntrySelection()

		if len(m.history) == 0 || m.history[len(m.history)-1].Path != m.path {
			m.history = append(m.history, snapshotFromModel(m))
		}
		m.path = selected.Path
		m.selected = 0
		m.offset = 0
		m.status = "正在扫描..."
		m.scanning = true
		m.isOverview = false
		m.viewNeedsRefresh = false

		atomic.StoreInt64(m.filesScanned, 0)
		atomic.StoreInt64(m.dirsScanned, 0)
		atomic.StoreInt64(m.bytesScanned, 0)
		if m.currentPath != nil {
			m.currentPath.Store("")
		}

		m.resetLargeFilter()
		if cached, ok := m.cachedListing(m.path); ok {
			m.directory = cached.directory
			m.clearSelections()
			m.entriesAll = slices.Clone(cached.Entries)
			m.entries = m.entriesAll
			m.largeFilesAll = slices.Clone(cached.LargeFiles)
			m.largeFiles = m.largeFilesAll
			m.totalSize = cached.TotalSize
			m.scanState = cached.State
			m.scanTransient = cached.NeedsRefresh
			m.totalFiles = cached.TotalFiles
			m.viewNeedsRefresh = cached.NeedsRefresh
			m.selected = cached.Selected
			m.offset = cached.EntryOffset
			m.largeSelected = cached.LargeSelected
			m.largeOffset = cached.LargeOffset
			m.clampEntrySelection()
			m.clampLargeSelection()
			if cached.NeedsRefresh {
				m.status = fmt.Sprintf("已加载 %s 的缓存数据，正在刷新...", displayPath(m.path))
				m.scanning = true
				if m.totalFiles > 0 {
					m.lastTotalFiles = m.totalFiles
				}
				cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
				return m, cmd
			}
			m.status = fmt.Sprintf("%s 的缓存视图", displayPath(m.path))
			m.scanning = false
			return m, nil
		}
		m.clearListing()
		cmd := tea.Batch(m.scanCmd(m.path), m.startTick())
		return m, cmd
	}
	m.status = fmt.Sprintf("文件: %s，%s", selected.Name, humanizeBytes(selected.Size))
	return m, nil
}

func scanOverviewPathCmd(path string, index int, publication *scanPublication) tea.Cmd {
	return func() tea.Msg {
		size, err := measureInsightSize(publication.ctx, path)
		return overviewSizeMsg{
			publication: publication,
			Path:        path,
			Index:       index,
			Size:        size,
			Err:         err,
		}
	}
}

// Cancel before invalidating stored measurements, so an in-flight scan cannot
// publish pre-delete bytes after the invalidation has finished.
func (m *model) cancelOverviewScans(removedPaths []string) {
	for path, publication := range m.overviewScanningSet {
		if len(removedPaths) == 0 || pathTouchesRemoved(path, removedPaths) {
			publication.cancel()
			delete(m.overviewScanningSet, path)
		}
	}
}

// deleteSizeLabels gives each path about to be deleted the size the view
// showed for it, so its operations.log row says how much went.
func (m model) deleteSizeLabels(paths []string) map[string]string {
	sizes := make(map[string]string, len(paths))
	wanted := make(map[string]bool, len(paths))
	for _, path := range paths {
		wanted[path] = true
	}
	for _, entry := range m.entries {
		if wanted[entry.Path] {
			sizes[entry.Path] = measuredSizeLabel(entry.Size, entry.State)
		}
	}
	for _, file := range m.largeFiles {
		if wanted[file.Path] {
			sizes[file.Path] = humanizeBytes(file.Size)
		}
	}
	return sizes
}
