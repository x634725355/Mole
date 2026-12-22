//go:build darwin

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	tea "charm.land/bubbletea/v2"
)

var (
	jsonMode = flag.Bool("json", false, "以 JSON 输出分析结果，而不是打开交互界面")
)

// parsedPaths holds the positional paths parseArgs collected. flag.Args() only
// holds what followed the last flag, so it cannot be read after
// interspersed parsing.
var parsedPaths []string

// scanPaths returns the positional paths parseArgs collected.
func scanPaths() []string {
	return parsedPaths
}

// usageText is the help every other Mole subcommand prints by hand. The Go flag
// package would otherwise render "Usage of /usr/local/bin/analyze-go:", naming a
// bundled binary the user never typed, so the text is written out here instead.
const usageText = `用法: mo analyze [选项] [路径...]

查看磁盘占用。未指定路径时，扫描整机概览。

选项:
  --json          以 JSON 输出分析结果（多个路径时为 JSONL）
  -h, --help      显示此帮助信息

示例:
  mo analyze                     整机概览
  mo analyze ~/Library           扫描一个目录
  mo analyze --json /Volumes     机器可读输出
  mo analyze --json ~/A ~/B      以 JSONL 扫描多个目录
`

// parseArgs applies Mole's CLI conventions to the flag package: help goes to
// stdout and exits 0, and an unknown flag goes to stderr and exits 1 the way
// every bash subcommand does, rather than the flag package's stderr-and-2.
// It returns the exit code and whether main should keep running.
func parseArgs(args []string, stdout, stderr io.Writer) (int, bool) {
	flag.CommandLine.Init("mo analyze", flag.ContinueOnError)
	// Parse must not print: this function decides which stream each message
	// belongs on, and the default handler writes usage to stderr for both.
	flag.CommandLine.SetOutput(io.Discard)
	flag.CommandLine.Usage = func() {}

	paths, err := parseInterspersed(flag.CommandLine, args)
	switch {
	case errors.Is(err, flag.ErrHelp):
		_, _ = fmt.Fprint(stdout, usageText)
		return 0, false
	case err != nil:
		_, _ = fmt.Fprintln(stderr, flagErrorText(err))
		_, _ = fmt.Fprintln(stderr, "请运行 'mo analyze --help' 查看用法")
		return 1, false
	}
	parsedPaths = paths
	return 0, true
}

func flagErrorText(err error) string {
	msg := err.Error()
	const undefined = "flag provided but not defined: "
	if strings.HasPrefix(msg, undefined) {
		return "未定义的选项: " + strings.TrimPrefix(msg, undefined)
	}
	return msg
}

// parseInterspersed accepts flags on either side of a path, so
// `mo analyze ~/Downloads --json` means the same as `mo analyze --json
// ~/Downloads`. The flag package stops at the first positional; this parses,
// takes that positional, and parses the rest again. A literal -- still ends
// flags, so a path that starts with '-' is passed after it. Every flag here is
// boolean, so an argument just before the stop point equal to -- can only be
// the terminator; a flag that takes a value would need a stricter check.
func parseInterspersed(fs *flag.FlagSet, args []string) ([]string, error) {
	var paths []string
	rest := args
	for {
		if err := fs.Parse(rest); err != nil {
			return nil, err
		}
		remaining := fs.Args()
		consumed := len(rest) - len(remaining)
		if consumed > 0 && rest[consumed-1] == "--" {
			return append(paths, remaining...), nil
		}
		if len(remaining) == 0 {
			return paths, nil
		}
		paths = append(paths, remaining[0])
		rest = remaining[1:]
	}
}

func main() {
	if code, keepGoing := parseArgs(os.Args[1:], os.Stdout, os.Stderr); !keepGoing {
		os.Exit(code)
	}

	targets, isOverview, err := resolveScanTargets(os.Getenv("MO_ANALYZE_PATH"), scanPaths(), *jsonMode)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}

	go pruneAnalyzerCache()
	if *jsonMode {
		runJSONMode(targets, isOverview)
	} else {
		runTUIMode(targets[0], isOverview)
	}
}

// resolveScanTarget decides which scan a single-target invocation asks for.
// Kept separate from main so the overview-vs-directory routing has a test that
// fails when it flips: an end-to-end overview scan measures the real
// /Applications and /Library, which cost 106s of a single CI test file's 134s.
func resolveScanTarget(envPath string, args []string) (string, bool, error) {
	target := envPath
	if target == "" && len(args) > 0 {
		target = args[0]
	}

	// No explicit target means the machine-wide overview, not the root
	// directory: "/" is only where the overview rows are anchored.
	if target == "" {
		return "/", true, nil
	}

	abs, err := filepath.Abs(target)
	if err != nil {
		return "", false, fmt.Errorf("无法解析 %q: %v", target, err)
	}
	return abs, false, nil
}

// resolveScanTargets resolves one or more targets. Multiple positional paths
// are accepted only in --json mode, where each path is emitted as one JSONL
// line; the interactive TUI always browses a single root or the overview.
func resolveScanTargets(envPath string, args []string, isJSON bool) ([]string, bool, error) {
	if envPath != "" || len(args) <= 1 {
		abs, isOverview, err := resolveScanTarget(envPath, args)
		if err != nil {
			return nil, false, err
		}
		return []string{abs}, isOverview, nil
	}

	if !isJSON {
		return nil, false, errors.New("多个路径仅在使用 --json 时可用\n请运行 'mo analyze --help' 查看用法")
	}

	targets := make([]string, 0, len(args))
	for _, arg := range args {
		abs, err := filepath.Abs(arg)
		if err != nil {
			return nil, false, fmt.Errorf("无法解析 %q: %v", arg, err)
		}
		targets = append(targets, abs)
	}
	return targets, false, nil
}

func runTUIMode(path string, isOverview bool) {
	m := newModel(path, isOverview)
	defer m.cancelBackgroundCacheWrites(nil)
	// Warm overview cache only when the user opens a specific directory.
	// Overview mode already schedules the same measurements for the foreground UI;
	// running the prefetcher there doubles the du/io workload on cold start.
	if !isOverview {
		prefetchCtx, prefetchCancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer prefetchCancel()
		m.startOverviewPrefetch(prefetchCtx)
	}

	p := tea.NewProgram(m)
	final, err := p.Run()
	if finalModel, ok := final.(model); ok {
		m = finalModel
	}
	m.stopMeasurementsForExit()
	if err != nil {
		fmt.Fprintf(os.Stderr, "分析器错误: %v\n", err)
		os.Exit(1)
	}
}

func newModel(path string, isOverview bool) model {
	var filesScanned, dirsScanned, bytesScanned int64
	currentPath := &atomic.Value{}
	currentPath.Store("")
	var diskFreeBytes int64
	var stat syscall.Statfs_t
	if err := syscall.Statfs(path, &stat); err == nil {
		diskFreeBytes = int64(stat.Bavail) * int64(stat.Bsize)
	}

	m := model{
		path:                path,
		selected:            0,
		status:              "正在准备扫描...",
		diskFree:            diskFreeBytes,
		scanning:            !isOverview,
		filesScanned:        &filesScanned,
		dirsScanned:         &dirsScanned,
		bytesScanned:        &bytesScanned,
		currentPath:         currentPath,
		showLargeFiles:      false,
		isOverview:          isOverview,
		cache:               make(map[string]historyEntry),
		overviewSizeCache:   make(map[string]int64),
		overviewScanningSet: make(map[string]*scanPublication),
		cachePublications:   make(map[string]*scanPublication),
		multiSelected:       make(map[string]bool),
		largeMultiSelected:  make(map[string]bool),
		liveSortMode:        liveSortFreezeOnMove,
		snapshotRunner:      runLocalSnapshotCommand,
	}

	if isOverview {
		m.scanning = false
		m.hydrateOverviewEntries()
		m.selected = 0
		m.offset = 0
		if nextPendingOverviewIndex(m.entries) >= 0 {
			m.overviewScanning = true
			m.status = "正在检查系统文件夹..."
		} else {
			m.status = "就绪"
		}
	}

	// Try to peek last total files for progress bar, even if cache is stale
	if !isOverview {
		if total, err := peekCacheTotalFiles(path); err == nil && total > 0 {
			m.lastTotalFiles = total
		}
	}

	return m
}

func createOverviewEntries() []dirEntry {
	return createOverviewEntriesWithInsights(createInsightEntries())
}

func createOverviewEntriesWithInsights(insightEntries []dirEntry) []dirEntry {
	home := os.Getenv("HOME")
	entries := []dirEntry{}

	// Separate Home and ~/Library to avoid double counting.
	if home != "" {
		home = filepath.Clean(home)
		entries = append(entries, dirEntry{Name: "主目录", Path: home, IsDir: true, Size: -1})

		userLibrary := filepath.Join(home, "Library")
		if _, err := os.Stat(userLibrary); err == nil {
			// Renamed from "App Library" to "User Library" so it parallels
			// "System Library" (`/Library`) and is not confused with
			// `/Applications`. Path unchanged.
			entries = append(entries, dirEntry{Name: "用户资源库", Path: userLibrary, IsDir: true, Size: -1})
		}
	}

	entries = append(entries, systemOverviewRoots()...)
	entries = append(entries, mountedVolumeOverviewEntries()...)

	// Hidden space insights: paths that silently accumulate disk usage.
	entries = append(entries, insightEntries...)

	return entries
}

func systemOverviewRoots() []dirEntry {
	return []dirEntry{
		{Name: "应用程序", Path: "/Applications", IsDir: true, Size: -1},
		{Name: "系统资源库", Path: "/Library", IsDir: true, Size: -1},
	}
}

func sumKnownEntrySizes(entries []dirEntry) int64 {
	var total int64
	for _, entry := range entries {
		if entry.Size > 0 {
			total += entry.Size
		}
	}
	return total
}

func nextPendingOverviewIndex(entries []dirEntry) int {
	for i, entry := range entries {
		if entry.Size < 0 {
			return i
		}
	}
	return -1
}

func hasPendingOverviewEntries(entries []dirEntry) bool {
	for _, entry := range entries {
		if entry.Size < 0 {
			return true
		}
	}
	return false
}

func safeOpen(path string, reveal bool) error {
	if err := validatePath(path); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), openCommandTimeout)
	defer cancel()
	args := []string{path}
	if reveal {
		args = []string{"-R", path}
	}
	return exec.CommandContext(ctx, "open", args...).Run()
}

// An absolute path, so a same-named tool on PATH never receives the paths.
const clipboardBinary = "/usr/bin/pbcopy"

// A variable, so tests can replace it and leave the real clipboard alone.
var copyToClipboard = func(text string) error {
	ctx, cancel := context.WithTimeout(context.Background(), openCommandTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, clipboardBinary)
	cmd.Stdin = strings.NewReader(text)
	// pbcopy reads its input in the locale encoding. In a C or unset locale
	// it turns non-ASCII file names into mojibake.
	cmd.Env = append(os.Environ(), "LC_ALL=en_US.UTF-8")
	return cmd.Run()
}

// safePreview opens the file with the default macOS application.
func safePreview(path string) error {
	if err := validatePath(path); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), openCommandTimeout)
	defer cancel()
	return exec.CommandContext(ctx, "open", path).Run()
}
