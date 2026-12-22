package main

import (
	"fmt"
	"strings"
)

func localizeBatteryHealthLabel(label string) string {
	switch label {
	case "Healthy", "正常", "健康":
		return "健康"
	case "Fair", "一般":
		return "一般"
	case "Service Soon", "即将需要维修", "尽快检修":
		return "尽快检修"
	default:
		return localizeBatteryCondition(label)
	}
}

func localizeBatteryCondition(health string) string {
	switch strings.ToLower(strings.TrimSpace(health)) {
	case "check battery":
		return "请检查电池"
	case "permanent battery failure":
		return "电池永久故障"
	case "service recommended":
		return "建议检修"
	case "service battery":
		return "请检修电池"
	case "replace soon":
		return "请尽快更换"
	case "replace now":
		return "请立即更换"
	case "good":
		return "良好"
	case "normal":
		return "正常"
	default:
		return health
	}
}

func localizeHealthScoreMsg(msg string) string {
	band, rest, found := strings.Cut(msg, ": ")
	band = localizeHealthBand(band)
	if !found {
		return band
	}
	parts := strings.Split(rest, ", ")
	for i, part := range parts {
		parts[i] = localizeHealthIssue(part)
	}
	return band + "：" + strings.Join(parts, "，")
}

func localizeHealthBand(band string) string {
	switch band {
	case "Excellent":
		return "优秀"
	case "Good":
		return "良好"
	case "Fair":
		return "一般"
	case "Needs Attention":
		return "需要关注"
	default:
		return band
	}
}

func localizeHealthIssue(issue string) string {
	switch issue {
	case "High CPU":
		return "CPU 过高"
	case "High Memory":
		return "内存过高"
	case "Memory Pressure":
		return "内存压力"
	case "Critical Memory":
		return "内存严重不足"
	case "Disk Almost Full":
		return "磁盘即将写满"
	case "Disk SMART Failing":
		return "磁盘 SMART 故障"
	case "Overheating":
		return "过热"
	case "Heavy Disk IO":
		return "磁盘 I/O 繁重"
	case "Battery Service Soon":
		return "电池需尽快检修"
	case "Restart Recommended":
		return "建议重启"
	default:
		return issue
	}
}

func localizeHardwarePlaceholder(value string) string {
	if value == "Unknown" {
		return "未知"
	}
	return value
}

func localizeUptime(uptime string) string {
	uptime = strings.TrimSpace(uptime)
	if uptime == "" {
		return ""
	}
	var days, hours, mins int
	if n, err := fmt.Sscanf(uptime, "%dd %dh", &days, &hours); err == nil && n == 2 {
		return fmt.Sprintf("%d天 %d小时", days, hours)
	}
	if n, err := fmt.Sscanf(uptime, "%dh %dm", &hours, &mins); err == nil && n == 2 {
		return fmt.Sprintf("%d小时 %d分钟", hours, mins)
	}
	if n, err := fmt.Sscanf(uptime, "%dm", &mins); err == nil && n == 1 {
		return fmt.Sprintf("%d分钟", mins)
	}
	return uptime
}

func localizeCLIError(err error) string {
	if err == nil {
		return ""
	}
	s := err.Error()
	switch {
	case strings.HasPrefix(s, "flag provided but not defined: "):
		return "未定义的选项: " + strings.TrimPrefix(s, "flag provided but not defined: ")
	case strings.HasPrefix(s, "flag needs an argument: "):
		return "选项缺少参数: " + strings.TrimPrefix(s, "flag needs an argument: ")
	case strings.HasPrefix(s, "invalid boolean value "):
		return "无效的布尔值: " + strings.TrimPrefix(s, "invalid boolean value ")
	case strings.HasPrefix(s, "invalid value "):
		return "无效取值: " + strings.TrimPrefix(s, "invalid value ")
	default:
		return s
	}
}
