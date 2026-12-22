// Package main provides the mo status command for real-time system monitoring.
package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
)

const (
	refreshInterval      = time.Second
	processWatchInterval = refreshInterval
	slowRefreshInterval  = 30 * time.Second
)

var (
	// Command-line flags
	jsonOutput       = flag.Bool("json", false, "以 JSON 输出指标，而不是打开 TUI")
	procCPUThreshold = flag.Float64("proc-cpu-threshold", 100, "进程持续超过此 CPU 百分比时告警")
	procCPUWindow    = flag.Duration("proc-cpu-window", 5*time.Minute, "进程须连续超过 CPU 阈值的时长")
	procCPUAlerts    = flag.Bool("proc-cpu-alerts", true, "启用持续高 CPU 进程告警")

	// Watch mode: stream NDJSON (one snapshot per line) from a single warm collector.
	watchMode     = flag.Bool("watch", false, "以 NDJSON 持续输出指标，而不是一次性 TUI/JSON")
	watchInterval = flag.String("interval", "", "配合 --watch 的采集间隔（例如 1s、2s）；默认 1s")
)

func shouldUseJSONOutput(forceJSON bool, stdout *os.File) bool {
	if forceJSON {
		return true
	}
	if stdout == nil {
		return false
	}
	info, err := stdout.Stat()
	if err != nil {
		return false
	}
	return (info.Mode() & os.ModeCharDevice) == 0
}

type tickMsg struct{}
type animTickMsg struct{ gen uint64 }

type model struct {
	collector     *Collector
	width         int
	height        int
	metrics       MetricsSnapshot
	errMessage    string
	schedule      collectionSchedule
	fullCollected bool
	lastUpdated   time.Time
	collecting    bool
	animFrame     int
	animGen       uint64 // current animation chain; ticks from older chains are dropped
	catHidden     bool   // true = hidden, false = visible
	cpuCores      int    // how many CPU cores to list; 0 = all
	metricsRev    uint64
	bodyCache     *statusBodyCache
}

type statusBodyCache struct {
	valid         bool
	rev           uint64
	width         int
	height        int
	cpuCores      int
	fullCollected bool
	catHidden     bool
	errMessage    string
	body          string
}

// padViewToHeight ensures the rendered frame always overwrites the full
// terminal region by padding with empty lines up to the current height.
func padViewToHeight(view string, height int) string {
	if height <= 0 {
		return view
	}

	contentHeight := lipgloss.Height(view)
	if contentHeight >= height {
		return view
	}

	return view + strings.Repeat("\n", height-contentHeight)
}

func newModel() model {
	return model{
		collector: NewCollector(processWatchOptionsFromFlags()),
		catHidden: loadCatHidden(),
		cpuCores:  loadCPUCores(),
		bodyCache: &statusBodyCache{},
	}
}

func processWatchOptionsFromFlags() ProcessWatchOptions {
	return ProcessWatchOptions{
		Enabled:      *procCPUAlerts,
		CPUThreshold: *procCPUThreshold,
		Window:       *procCPUWindow,
	}
}

func validateFlags() error {
	if *procCPUThreshold < 0 {
		return fmt.Errorf("--proc-cpu-threshold 必须 >= 0")
	}
	if *procCPUWindow <= 0 {
		return fmt.Errorf("--proc-cpu-window 必须 > 0")
	}
	return nil
}

func (m model) Init() tea.Cmd {
	if m.catHidden {
		return tickAfter(0)
	}
	return tea.Batch(tickAfter(0), animTick(m.animGen))
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.KeyMsg:
		switch msg.String() {
		case "q", "esc", "ctrl+c":
			return m, tea.Quit
		case "k":
			// Toggle cat visibility and persist preference
			m.catHidden = !m.catHidden
			saveCatHidden(m.catHidden)
			// Retire any tick still in flight; showing starts one fresh chain.
			m.animGen++
			if !m.catHidden {
				return m, animTick(m.animGen)
			}
			return m, nil
		case "c":
			// Cycle how many CPU cores the card lists (2 → 4 → 8 → all) and persist.
			m.cpuCores = nextCPUCores(m.cpuCores)
			saveCPUCores(m.cpuCores)
			return m, nil
		}
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		return m, nil
	case tickMsg:
		if m.collecting {
			return m, nil
		}
		m.collecting = true
		return m, m.collectCmd(m.schedule.nextMode(time.Now()))
	case collectionResult:
		if msg.err != nil {
			m.errMessage = msg.err.Error()
		} else {
			m.errMessage = ""
		}
		if !msg.data.CollectedAt.IsZero() {
			m.metrics = msg.data
			m.lastUpdated = msg.data.CollectedAt
			m.metricsRev++
		}
		if msg.mode == collectionFull && msg.err == nil {
			m.fullCollected = true
		}
		m.collecting = false
		delay := m.schedule.recordCompletion(msg, refreshInterval)
		return m, tickAfter(delay)
	case animTickMsg:
		if m.catHidden || msg.gen != m.animGen {
			return m, nil
		}
		m.animFrame++
		return m, animTickWithSpeed(m.animGen, m.metrics.CPU.Usage)
	}
	return m, nil
}

func (m model) View() string {
	if !m.schedule.hasSnapshot {
		return "正在加载..."
	}

	termWidth := m.width
	if termWidth <= 0 {
		termWidth = 80
	}

	header, mole := renderHeader(m.metrics, m.errMessage, m.animFrame, termWidth, m.catHidden)
	alertBar := renderProcessAlertBar(
		m.metrics.ProcessAlerts,
		m.metrics.ProcessStale,
		m.metrics.ProcessCollectedAt,
		termWidth,
	)

	// Fast path for cat-animation ticks: cards, alert bar, and terminal size
	// stay fixed across frames, so reuse cached rendered card body.
	if m.bodyCache != nil && m.bodyCache.valid &&
		m.bodyCache.rev == m.metricsRev &&
		m.bodyCache.width == termWidth &&
		m.bodyCache.height == m.height &&
		m.bodyCache.cpuCores == m.cpuCores &&
		m.bodyCache.fullCollected == m.fullCollected &&
		m.bodyCache.catHidden == m.catHidden &&
		m.bodyCache.errMessage == m.errMessage {
		parts := []string{header}
		if alertBar != "" {
			parts = append(parts, alertBar)
		}
		if mole != "" {
			parts = append(parts, mole)
		}
		parts = append(parts, m.bodyCache.body)
		output := lipgloss.JoinVertical(lipgloss.Left, parts...)
		return padViewToHeight(output, m.height)
	}

	buildBody := func(cpuCores int, twoColumns bool) string {
		if !twoColumns {
			cardWidth := termWidth
			if cardWidth > 2 {
				cardWidth -= 2
			}
			cards := buildCards(m.metrics, cardWidth, cpuCores, m.fullCollected)

			rendered := make([]string, 0, len(cards)*2)
			for i, c := range cards {
				if i > 0 {
					rendered = append(rendered, "")
				}
				rendered = append(rendered, renderCard(c, cardWidth))
			}
			return lipgloss.JoinVertical(lipgloss.Left, rendered...)
		}
		cardWidth := max(24, termWidth/2-4)
		cards := buildCards(m.metrics, cardWidth, cpuCores, m.fullCollected)
		return renderTwoColumns(cards, termWidth)
	}

	assembleOutput := func(cardBody string) string {
		// Combine header, mole, and cards with consistent spacing
		parts := []string{header}
		if alertBar != "" {
			parts = append(parts, alertBar)
		}
		if mole != "" {
			parts = append(parts, mole)
		}
		parts = append(parts, cardBody)
		return lipgloss.JoinVertical(lipgloss.Left, parts...)
	}

	// Every extra core is another card row, and the frame has no scrollback: on
	// a 20-core Mac "all" adds ~18 lines and pushes the lower cards off a short
	// window. Step the preference back down until the frame fits; the stored
	// preference is untouched, so a taller window gets it back.
	cpuCores := m.cpuCores
	twoColumns := termWidth > 80
	body := buildBody(cpuCores, twoColumns)
	output := assembleOutput(body)
	for m.height > 0 && lipgloss.Height(output) > m.height && cpuCores != cpuCoresCycle[0] {
		cpuCores = smallerCPUCores(cpuCores)
		body = buildBody(cpuCores, twoColumns)
		output = assembleOutput(body)
	}
	// Reuse the two-column layout when a short console cannot fit the stacked
	// cards. Keep tall narrow windows stacked and preserve every card.
	if m.height > 0 && lipgloss.Height(output) > m.height && !twoColumns && termWidth >= 60 {
		body = buildBody(cpuCores, true)
		output = assembleOutput(body)
	}
	if m.bodyCache != nil {
		m.bodyCache.valid = true
		m.bodyCache.rev = m.metricsRev
		m.bodyCache.width = termWidth
		m.bodyCache.height = m.height
		m.bodyCache.cpuCores = m.cpuCores
		m.bodyCache.fullCollected = m.fullCollected
		m.bodyCache.catHidden = m.catHidden
		m.bodyCache.errMessage = m.errMessage
		m.bodyCache.body = body
	}
	return padViewToHeight(output, m.height)
}

func (m model) collectCmd(mode collectionMode) tea.Cmd {
	return func() tea.Msg {
		return m.collector.collectMode(mode)
	}
}

func tickAfter(delay time.Duration) tea.Cmd {
	return tea.Tick(delay, func(time.Time) tea.Msg { return tickMsg{} })
}

func animTick(gen uint64) tea.Cmd {
	return tea.Tick(200*time.Millisecond, func(time.Time) tea.Msg { return animTickMsg{gen: gen} })
}

func animTickWithSpeed(gen uint64, cpuUsage float64) tea.Cmd {
	// Higher CPU = faster animation.
	interval := max(300-int(cpuUsage*2.5), 50)
	return tea.Tick(time.Duration(interval)*time.Millisecond, func(time.Time) tea.Msg { return animTickMsg{gen: gen} })
}

// runJSONMode collects metrics once and outputs as JSON.
func runJSONMode() {
	collector := NewCollector(processWatchOptionsFromFlags())

	data, err := collector.Collect()
	if code := writeJSONSnapshot(os.Stdout, os.Stderr, data, err); code != 0 {
		os.Exit(code)
	}
}

// writeJSONSnapshot follows the watch stream and the dashboard: one failed
// collector is reported on stderr, and the metrics that did succeed are still
// printed and exit 0. A snapshot with no core metrics, or an encoding error, fails.
func writeJSONSnapshot(stdout, stderr io.Writer, data MetricsSnapshot, err error) int {
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "状态采集失败: %v\n", err)
	}
	if !hasCoreMetrics(data) {
		if err == nil {
			_, _ = fmt.Fprintln(stderr, "状态采集失败: 未采集到任何指标")
		}
		return 1
	}

	encoder := json.NewEncoder(stdout)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(data); err != nil {
		_, _ = fmt.Fprintf(stderr, "JSON 编码失败: %v\n", err)
		return 1
	}
	return 0
}

// CollectedAt records the attempt even if every collector failed. Core metrics
// establish a usable sample; idle CPU and an empty process list are valid too.
func hasCoreMetrics(data MetricsSnapshot) bool {
	if data.CPU.LogicalCPU > 0 || data.Memory.Total > 0 || data.ProcessCollectedAt != nil {
		return true
	}
	for _, disk := range data.Disks {
		if disk.Total > 0 {
			return true
		}
	}
	return false
}

// runTUIMode runs the interactive terminal UI.
func runTUIMode() {
	p := tea.NewProgram(newModel(), tea.WithAltScreen())
	if _, err := p.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "系统状态错误: %v\n", err)
		os.Exit(1)
	}
}

func parseWatchInterval(raw string) (time.Duration, error) {
	if raw == "" {
		return refreshInterval, nil
	}

	d, err := time.ParseDuration(raw)
	if err != nil {
		return 0, fmt.Errorf("无效的 --interval %q（例如 1s、2s）: %w", raw, err)
	}
	if d <= 0 {
		return 0, fmt.Errorf("无效的 --interval %q（必须 > 0）", raw)
	}
	return d, nil
}

// usageText is the help every other Mole subcommand prints by hand. The Go flag
// package would otherwise render "Usage of /usr/local/bin/status-go:", naming a
// bundled binary the user never typed, so the text is written out here instead.
const usageText = `用法: mo status [选项]

监控系统健康。不带选项时打开交互式仪表盘；若 stdout 不是终端，则输出一份 JSON 快照。

选项:
  --json                          输出一份 JSON 指标快照
  --watch                         以 NDJSON 持续输出快照
  --interval 时长                 配合 --watch，采集间隔（默认 1s）
  --proc-cpu-alerts               启用高 CPU 进程告警（默认 true）
  --proc-cpu-threshold 百分比     超过此 CPU 百分比时告警（默认 100）
  --proc-cpu-window 时长          超过阈值持续多久后告警（默认 5m）
  -h, --help                      显示此帮助信息

示例:
  mo status                       交互式仪表盘
  mo status --json                一份机器可读快照
  mo status --watch --interval 2s 持续 NDJSON 流
`

// parseArgs applies Mole's CLI conventions to the flag package: help goes to
// stdout and exits 0, and a bad invocation goes to stderr and exits 1 the way
// every bash subcommand does, rather than the flag package's stderr-and-2.
// It returns the exit code and whether main should keep running.
func parseArgs(args []string, stdout, stderr io.Writer) (int, bool) {
	flag.CommandLine.Init("mo status", flag.ContinueOnError)
	// Parse must not print: this function decides which stream each message
	// belongs on, and the default handler writes usage to stderr for both.
	flag.CommandLine.SetOutput(io.Discard)
	flag.CommandLine.Usage = func() {}

	err := flag.CommandLine.Parse(args)
	// Parse stops at the first non-flag, leaving any later options unread.
	if err == nil && flag.NArg() > 0 {
		err = fmt.Errorf("意外参数: %s", flag.Arg(0))
	}
	switch {
	case errors.Is(err, flag.ErrHelp):
		_, _ = fmt.Fprint(stdout, usageText)
		return 0, false
	case err != nil:
		_, _ = fmt.Fprintln(stderr, localizeCLIError(err))
		_, _ = fmt.Fprintln(stderr, "请运行 'mo status --help' 查看用法")
		return 1, false
	}

	if err := validateFlags(); err != nil {
		_, _ = fmt.Fprintln(stderr, localizeCLIError(err))
		_, _ = fmt.Fprintln(stderr, "请运行 'mo status --help' 查看用法")
		return 1, false
	}
	return 0, true
}

func main() {
	if code, keepGoing := parseArgs(os.Args[1:], os.Stdout, os.Stderr); !keepGoing {
		os.Exit(code)
	}

	if *watchMode {
		interval, err := parseWatchInterval(*watchInterval)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			fmt.Fprintln(os.Stderr, "请运行 'mo status --help' 查看用法")
			os.Exit(1)
		}
		runWatchMode(interval)
		return
	}

	if shouldUseJSONOutput(*jsonOutput, os.Stdout) {
		runJSONMode()
	} else {
		runTUIMode()
	}
}

func activeAlerts(alerts []ProcessAlert) []ProcessAlert {
	var active []ProcessAlert
	for _, alert := range alerts {
		if alert.Status == "active" {
			active = append(active, alert)
		}
	}
	return active
}
