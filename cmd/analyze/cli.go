package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

const usageText = `用法: mo analyze [选项] [路径]

浏览磁盘占用。不指定路径时显示文件夹与磁盘概览。

选项:
  --json          以 JSON 输出分析结果，而不是打开交互界面
  -h, --help      显示此帮助信息

示例:
  mo analyze                 文件夹与磁盘概览
  mo analyze ~\Downloads     扫描单个目录
  mo analyze D:\             扫描整个磁盘
  mo analyze --json D:\      输出机器可读结果
`

// cliOptions is what one invocation asked for. path is the legacy -path flag;
// args are the positional arguments left after the flags.
type cliOptions struct {
	path     string
	jsonMode bool
	args     []string
}

// parseArgs applies Mole's CLI conventions to the flag package: help goes to
// stdout and exits 0, and an unknown flag goes to stderr and exits 1. It
// returns the parsed options, the exit code and whether main should run. Like
// the macOS analyzer, flags must come before PATH: parsing stops at the first
// positional argument.
func parseArgs(args []string, stdout, stderr io.Writer) (cliOptions, int, bool) {
	flags := flag.NewFlagSet("mo analyze", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.Usage = func() {}
	pathFlag := flags.String("path", "", "要分析的路径")
	jsonFlag := flags.Bool("json", false, "以 JSON 输出分析结果，而不是打开交互界面")

	err := flags.Parse(args)
	switch {
	case errors.Is(err, flag.ErrHelp):
		_, _ = fmt.Fprint(stdout, usageText)
		return cliOptions{}, 0, false
	case err != nil:
		_, _ = fmt.Fprintln(stderr, err)
		_, _ = fmt.Fprintln(stderr, "请运行 'mo analyze --help' 查看用法")
		return cliOptions{}, 1, false
	}
	return cliOptions{path: *pathFlag, jsonMode: *jsonFlag, args: flags.Args()}, 0, true
}

// resolveScanTarget decides which scan an invocation asks for: no target means
// the overview, anything else must be an existing path.
func resolveScanTarget(envPath string, args []string) (string, bool, error) {
	target := envPath
	if target == "" && len(args) > 0 {
		target = args[0]
	}
	if target == "" {
		return overviewPath, true, nil
	}

	abs, err := filepath.Abs(target)
	if err != nil {
		return "", false, fmt.Errorf("无法解析 %q: %v", target, err)
	}
	if _, err := os.Stat(abs); err != nil {
		return "", false, fmt.Errorf("路径不存在: %s", abs)
	}
	return abs, false, nil
}
