package ui

import (
	"fmt"
	"path"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/egoist/mygo/ui"
	"kephal/internal/ui/kubai"

	"kephal/internal/domain"
	"kephal/internal/platform"
)

func (pt *parsedTool) setReadTargets(paths []string, zh bool) {
	pt.Category, pt.Icon = toolCatRead, kubai.BookOpen()
	pt.VerbRunning, pt.VerbDone, pt.Object = "Reading", "Read", "file"
	separator := ", "
	if zh {
		pt.VerbRunning, pt.VerbDone, pt.Object = "正在读取", "读取", "文件"
		separator = "、"
	}
	seen := make(map[string]bool)
	baseCount := make(map[string]int)
	for _, fp := range paths {
		if fp == "" || fp == "-" || seen[fp] {
			continue
		}
		seen[fp] = true
		pt.ReadFiles = append(pt.ReadFiles, fp)
		baseCount[shortBasePath(fp)]++
	}
	if len(pt.ReadFiles) == 1 {
		pt.FileKey = pt.ReadFiles[0]
		pt.Object = shortBasePath(pt.FileKey)
	} else if len(pt.ReadFiles) > 1 {
		names := make([]string, 0, len(pt.ReadFiles))
		for _, fp := range pt.ReadFiles {
			name := shortBasePath(fp)
			if baseCount[name] > 1 {
				name = normalizeEditFileKey(fp)
			}
			names = append(names, name)
		}
		pt.Object = strings.Join(names, separator)
	}
	verb := pt.VerbDone
	if pt.IsRunning {
		verb = pt.VerbRunning
	}
	if zh && len(pt.ReadFiles) == 0 {
		pt.Label = verb + pt.Object
	} else {
		pt.Label = verb + " " + pt.Object
	}
}

func (s *desktop) classifyShellCommand(rawCmd string, running bool, exitCode *int) parsedTool {
	unwrapped := unwrapShellCommand(rawCmd)
	seg := firstShellSegment(unwrapped)
	tokens := tokenizeShellWords(seg)
	cmdLines := countShellCommandLines(unwrapped)
	zh := s.isZH()
	withMultiSuffix := func(label string) string {
		if cmdLines < 2 || label == "" {
			return label
		}
		if zh {
			return fmt.Sprintf("%s 等 %d 条命令", label, cmdLines)
		}
		return fmt.Sprintf("%s (+%d cmds)", label, cmdLines-1)
	}
	attachMultiSub := func(p *parsedTool) {
		if cmdLines < 2 {
			return
		}
		note := fmt.Sprintf("+%d cmds", cmdLines-1)
		if zh {
			note = fmt.Sprintf("等 %d 条命令", cmdLines)
		}
		if p.ObjectSub != "" {
			p.ObjectSub += " · " + note
		} else {
			p.ObjectSub = note
		}
	}

	pt := parsedTool{
		Category:    toolCatCommand,
		Icon:        kubai.SquareTerminal(),
		RawCommand:  unwrapped,
		IsRunning:   running,
		ExitCode:    exitCode,
		VerbRunning: "正在运行",
		VerbDone:    "运行",
	}
	if !zh {
		pt.VerbRunning = "Running"
		pt.VerbDone = "Ran"
	}
	// Detect PowerShell here-string inline scripts (`@' ... '@ | python -`, `$code = @' ... '@`, etc.)
	// so we never leak raw `@'` / `@'"'` as the command summary.
	trimmedSeg := strings.TrimSpace(seg)
	if strings.HasPrefix(trimmedSeg, "@'") || strings.HasPrefix(trimmedSeg, `@"`) ||
		strings.HasSuffix(trimmedSeg, "@'") || strings.HasSuffix(trimmedSeg, `@"`) {
		lowFull := strings.ToLower(unwrapped)
		runner := "PowerShell"
		chip := "pwsh"
		switch {
		case strings.Contains(lowFull, "python") || strings.Contains(lowFull, "py -"):
			runner = "python"
			chip = "python"
		case strings.Contains(lowFull, "node ") || strings.Contains(lowFull, "| node"):
			runner = "node"
			chip = "node"
		case strings.Contains(lowFull, "sqlite3"):
			runner = "sqlite3"
			chip = "sql"
		case strings.Contains(lowFull, "go run"):
			runner = "go"
			chip = "go"
		}
		pt.Category = toolCatScript
		pt.Icon = kubai.Terminal()
		pt.Chip = chip
		touched := extractScriptTouchedFiles(unwrapped)
		pt.EditFiles = touched
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在运行脚本", "运行脚本"
			if len(touched) == 1 {
				pt.Object = shortBasePath(touched[0].Path)
			} else if len(touched) > 1 {
				pt.Object = fmt.Sprintf("%d 个文件", len(touched))
			} else {
				pt.Object = runner + " 内联脚本"
			}
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
		} else {
			pt.VerbRunning, pt.VerbDone = "Running script", "Ran script"
			if len(touched) == 1 {
				pt.Object = shortBasePath(touched[0].Path)
			} else if len(touched) > 1 {
				pt.Object = fmt.Sprintf("%d files", len(touched))
			} else {
				pt.Object = runner + " inline script"
			}
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
		}
		return pt
	}
	if len(tokens) == 0 {
		if running {
			pt.Label = s.tr("Running command…")
		} else {
			pt.Label = s.tr("Ran command")
		}
		return pt
	}

	rawTool := strings.ToLower(path.Base(strings.ReplaceAll(tokens[0], `\`, `/`)))
	tool := strings.TrimSuffix(rawTool, ".exe")
	args := tokens[1:]
	// Shell quoting matters for read operands; structured Read tools already
	// provide literal paths. Keep the raw command for the inspector.
	staticReadArgs := func() bool {
		if !strings.ContainsAny(seg, "{}$\x60*?[<>\\") {
			return true
		}
		words, ok := shellSummaryWords(seg, true)
		if !ok || len(words) == 0 {
			return false
		}
		if strings.Contains(seg, "{") && !slices.Equal(words, tokens) {
			launcher := quotedShellLauncherRe.FindString(strings.TrimSpace(rawCmd))
			if launcher == "" {
				launcher = shellLauncherPrefixRe.FindString(strings.TrimSpace(rawCmd))
			}
			if launcher != "" && !strings.Contains(launcher, "bash") && !strings.Contains(launcher, "zsh") && !strings.Contains(launcher, "fish") {
				return false
			}
		}
		args = words[1:]
		return true
	}

	// Pick non-flag positional arguments (skipping option values for common short flags)
	positionals := func(skipValueFlags string, longValueFlags ...string) []string {
		var out []string
		for i := 0; i < len(args); i++ {
			a := args[i]
			if a == "--" {
				out = append(out, args[i+1:]...)
				break
			}
			if strings.HasPrefix(a, "-") && len(a) > 1 {
				if len(a) == 2 && strings.ContainsRune(skipValueFlags, rune(a[1])) || slices.Contains(longValueFlags, a) {
					i++
				}
				continue
			}
			out = append(out, a)
		}
		return out
	}

	// PowerShell named parameter extractor (case-insensitive, e.g. -Path foo or positional)
	psParam := func(names ...string) string {
		for i := 0; i < len(args); i++ {
			low := strings.ToLower(args[i])
			for _, name := range names {
				if low == "-"+name && i+1 < len(args) {
					return strings.Trim(args[i+1], `"'`)
				}
			}
		}
		return ""
	}
	psPositional := func() string {
		skipNext := false
		for i := 0; i < len(args); i++ {
			a := args[i]
			if skipNext {
				skipNext = false
				continue
			}
			low := strings.ToLower(a)
			if strings.HasPrefix(low, "-") {
				switch low {
				case "-path", "-literalpath", "-encoding", "-totalcount", "-head", "-tail",
					"-pattern", "-filter", "-depth", "-include", "-exclude", "-erroraction",
					"-ea", "-delimiter", "-readcount":
					skipNext = true
				}
				continue
			}
			return strings.Trim(a, `"'`)
		}
		return ""
	}

	// Detect PowerShell line range flags in full command string.
	detectPSRange := func(full string) string {
		if m := psSkipFirstRe.FindStringSubmatch(full); len(m) == 3 {
			skip, _ := strconv.Atoi(m[1])
			first, _ := strconv.Atoi(m[2])
			if first > 0 {
				return fmt.Sprintf("L%d–%d", skip+1, skip+first)
			}
		}
		if m := psTotalCountRe.FindStringSubmatch(full); len(m) == 2 {
			total, _ := strconv.Atoi(m[1])
			if total > 0 {
				return fmt.Sprintf("L1–%d", total)
			}
		}
		return ""
	}

	// Check chained commands: if multiple top-level segments exist and any mutates state,
	// avoid treating the entire chain as a read-only ExploreGroup step.
	allSegmentsReadOnly := func() bool {
		segs := splitTopLevelShellSegments(unwrapped)
		if len(segs) <= 1 {
			return true
		}
		for _, sg := range segs {
			toks := tokenizeShellWords(firstShellSegment(sg))
			if len(toks) == 0 {
				continue
			}
			t0 := strings.TrimSuffix(strings.ToLower(path.Base(strings.ReplaceAll(toks[0], `\`, `/`))), ".exe")
			switch t0 {
			case "cat", "nl", "head", "tail", "less", "more", "bat", "get-content", "gc", "type",
				"rg", "grep", "egrep", "fgrep", "ag", "ack", "findstr", "select-string", "sls",
				"ls", "tree", "dir", "find", "fd", "get-childitem", "gci", "pwd", "wc", "stat",
				"test-path", "where", "which", "get-command", "gcm":
				continue
			case "sed":
				for _, a := range toks[1:] {
					if a == "-i" || strings.HasPrefix(a, "-i") {
						return false
					}
				}
				continue
			case "git":
				sub := ""
				if len(toks) > 1 {
					sub = toks[1]
				}
				if !isReadOnlyGitSubcommand(sub) {
					return false
				}
				continue
			default:
				return false
			}
		}
		return true
	}

	switch tool {
	case "cat", "nl", "head", "tail", "less", "more", "bat", "get-content", "gc", "type":
		var paths []string
		if tool == "get-content" || tool == "gc" || tool == "type" {
			fp := psParam("path", "literalpath")
			if fp == "" {
				fp = psPositional()
			}
			paths = []string{fp}
			pt.ObjectSub = detectPSRange(unwrapped)
		} else {
			if !staticReadArgs() {
				break
			}
			switch tool {
			case "head", "tail":
				paths = positionals("nc", "--lines", "--bytes")
			case "nl":
				paths = positionals("bdfhilnsvw")
			case "bat":
				paths = positionals("lr", "--language", "--line-range", "--theme", "--style", "--color", "--paging")
			default:
				paths = positionals("")
			}
			for i := 0; i < len(args); i++ {
				if args[i] == "-n" && i+1 < len(args) {
					if n, err := strconv.Atoi(strings.TrimPrefix(args[i+1], "+")); err == nil && n > 0 {
						if tool == "head" {
							pt.ObjectSub = fmt.Sprintf("L1–%d", n)
						} else if tool == "tail" {
							pt.ObjectSub = fmt.Sprintf("末尾 %d 行", n)
							if !zh {
								pt.ObjectSub = fmt.Sprintf("last %d", n)
							}
						}
					}
				}
			}
		}
		pt.IsExplore = allSegmentsReadOnly()
		pt.setReadTargets(paths, zh)
		return pt

	case "sed":
		// `sed -n '1,200p' path/to/file` is a read; `sed -i` is an edit
		isInPlace := false
		for _, a := range args {
			if a == "-i" || strings.HasPrefix(a, "-i") {
				isInPlace = true
				break
			}
		}
		if isInPlace || !staticReadArgs() {
			break
		}
		pos := positionals("ef", "--expression", "--file")
		hasScript := slices.ContainsFunc(args, func(arg string) bool {
			return strings.HasPrefix(arg, "-e") || strings.HasPrefix(arg, "-f") ||
				arg == "--file" || arg == "--expression" || strings.HasPrefix(arg, "--file=") || strings.HasPrefix(arg, "--expression=")
		})
		if !hasScript && len(pos) > 0 {
			if m := sedRangeRe.FindStringSubmatch(pos[0]); len(m) == 3 {
				pt.ObjectSub = fmt.Sprintf("L%s–%s", m[1], m[2])
			}
			pos = pos[1:]
		}
		if len(pos) > 0 {
			pt.IsExplore = allSegmentsReadOnly()
			pt.setReadTargets(pos, zh)
			return pt
		}

	case "rg", "grep", "egrep", "fgrep", "ag", "ack", "findstr", "select-string", "sls":
		isFilesMode := false
		for _, a := range args {
			if a == "--files" || a == "-l" || a == "--files-with-matches" {
				isFilesMode = true
				break
			}
		}
		if isFilesMode && tool == "rg" {
			pt.Category = toolCatList
			pt.Icon = kubai.Folder()
			pt.IsExplore = allSegmentsReadOnly()
			pos := positionals("gtemABCGf")
			scope := ""
			if len(pos) > 0 {
				scope = compactPathTail(pos[0])
			}
			if scope == "" {
				scope = "."
			}
			pt.Object = scope
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在列目录", "列目录"
				if running {
					pt.Label = strings.TrimSpace("正在查找文件 " + scope)
				} else {
					pt.Label = strings.TrimSpace("查找文件 " + scope)
				}
			} else {
				pt.VerbRunning, pt.VerbDone = "Listing", "Listed"
				if running {
					pt.Label = strings.TrimSpace("Listing files " + scope)
				} else {
					pt.Label = strings.TrimSpace("Listed files " + scope)
				}
			}
			return pt
		}
		pt.Category = toolCatSearch
		pt.Icon = kubai.Search()
		pt.IsExplore = allSegmentsReadOnly()
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在搜索", "搜索"
		} else {
			pt.VerbRunning, pt.VerbDone = "Searching", "Searched"
		}
		pattern, scope := "", ""
		if tool == "select-string" || tool == "sls" {
			pattern = cleanSearchPattern(psParam("pattern"))
			scope = compactPathTail(psParam("path"))
			if pattern == "" {
				pattern = cleanSearchPattern(psPositional())
			}
		} else {
			pos := positionals("gtemABCGf")
			if len(pos) > 0 {
				pattern = cleanSearchPattern(pos[0])
			}
			if len(pos) > 1 {
				scope = compactPathTail(pos[len(pos)-1])
			}
		}
		pt.Object = pattern
		pt.ObjectSub = scope
		if zh {
			verb := pt.VerbDone
			if running {
				verb = pt.VerbRunning
			}
			switch {
			case pattern != "" && scope != "":
				pt.Label = fmt.Sprintf(`%s "%s" · %s`, verb, pattern, scope)
			case pattern != "":
				pt.Label = fmt.Sprintf(`%s "%s"`, verb, pattern)
			default:
				pt.Label = verb + "代码"
			}
		} else {
			verb := pt.VerbDone
			if running {
				verb = pt.VerbRunning
			}
			switch {
			case pattern != "" && scope != "":
				pt.Label = fmt.Sprintf(`%s "%s" in %s`, verb, pattern, scope)
			case pattern != "":
				pt.Label = fmt.Sprintf(`%s "%s"`, verb, pattern)
			default:
				pt.Label = verb + " codebase"
			}
		}
		pt.Label = withMultiSuffix(pt.Label)
		attachMultiSub(&pt)
		return pt

	case "ls", "tree", "dir", "find", "fd", "get-childitem", "gci":
		pt.Category = toolCatList
		pt.Icon = kubai.FolderTree()
		pt.IsExplore = allSegmentsReadOnly()
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在列目录", "列目录"
		} else {
			pt.VerbRunning, pt.VerbDone = "Listing", "Listed"
		}
		scope := ""
		if tool == "get-childitem" || tool == "gci" {
			scope = compactPathTail(psParam("path", "literalpath"))
			if scope == "" {
				scope = compactPathTail(psPositional())
			}
		} else {
			pos := positionals("")
			if len(pos) > 0 {
				if tool == "find" || tool == "fd" {
					scope = compactPathTail(pos[0])
				} else {
					scope = compactPathTail(pos[len(pos)-1])
				}
			}
		}
		if scope == "" {
			scope = "."
		}
		pt.Object = scope
		if zh {
			if running {
				pt.Label = strings.TrimSpace("正在列出目录 " + scope)
			} else {
				pt.Label = strings.TrimSpace("列出目录 " + scope)
			}
		} else {
			if running {
				pt.Label = "Listing " + scope
			} else {
				pt.Label = "Listed " + scope
			}
		}
		return pt

	case "git":
		pt.Category = toolCatGit
		pt.Icon = kubai.GitBranch()
		subIdx := 0
		for subIdx+1 < len(args) && (args[subIdx] == "-C" || args[subIdx] == "-c") {
			subIdx += 2
		}
		sub := ""
		if subIdx < len(args) {
			sub = args[subIdx]
		}
		ro := isReadOnlyGitSubcommand(sub)
		pt.IsExplore = ro && allSegmentsReadOnly()
		pt.VerbRunning = "正在查 git"
		pt.VerbDone = "git"
		if !zh {
			pt.VerbRunning = "Checking git"
			pt.VerbDone = "git"
		}
		if !ro {
			if zh {
				pt.VerbRunning = "正在运行"
				pt.VerbDone = "git"
			} else {
				pt.VerbRunning = "Running"
				pt.VerbDone = "git"
			}
		}
		restObj := ""
		if subIdx < len(args) {
			restObj = strings.Join(args[subIdx:], " ")
		} else {
			restObj = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(seg), tokens[0]))
		}
		if restObj == "" {
			restObj = sub
		}
		pt.Object = cleanInlineCommandPreview(restObj, 48)
		if zh {
			switch sub {
			case "status":
				pt.Label = "检查 Git 状态"
			case "diff":
				pt.Label = "查看 Git 变更"
			case "log":
				pt.Label = "查看 Git 提交记录"
			default:
				verb := "运行"
				if running {
					verb = "正在运行"
				}
				pt.Label = verb + " " + cleanInlineCommandPreview(seg, 44)
			}
		} else {
			verb := "Ran"
			if running {
				verb = "Running"
			}
			pt.Label = verb + " " + cleanInlineCommandPreview(seg, 46)
		}
		pt.Label = withMultiSuffix(pt.Label)
		attachMultiSub(&pt)
		return pt

	case "go":
		sub := ""
		if len(args) > 0 {
			sub = strings.ToLower(args[0])
		}
		rest := strings.TrimSpace(strings.Join(args[min(1, len(args)):], " "))
		switch sub {
		case "test":
			pt.Category = toolCatTest
			pt.Icon = kubai.FlaskConical()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
			} else {
				pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
			}
			pt.Object = cleanInlineCommandPreview("go test "+rest, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		case "build", "vet", "install":
			pt.Category = toolCatBuild
			pt.Icon = kubai.Hammer()
			pt.IsVerify = true
			if sub == "vet" {
				if zh {
					pt.VerbRunning, pt.VerbDone = "正在检查", "检查"
				} else {
					pt.VerbRunning, pt.VerbDone = "Checking", "Checked"
				}
			} else if zh {
				pt.VerbRunning, pt.VerbDone = "正在编译", "编译"
			} else {
				pt.VerbRunning, pt.VerbDone = "Building", "Built"
			}
			pt.Object = cleanInlineCommandPreview("go "+sub+" "+rest, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}

	case "gofmt", "tsc", "eslint", "clippy", "golangci-lint", "cmake", "make":
		pt.Category = toolCatBuild
		pt.Icon = kubai.Hammer()
		pt.IsVerify = true
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在检查", "检查"
		} else {
			pt.VerbRunning, pt.VerbDone = "Checking", "Checked"
		}
		if tool == "cmake" || tool == "make" {
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在编译", "编译"
			} else {
				pt.VerbRunning, pt.VerbDone = "Building", "Built"
			}
		}
		pt.Object = cleanInlineCommandPreview(seg, 54)
		pt.Label = pt.VerbDone + " " + pt.Object
		if running {
			pt.Label = pt.VerbRunning + " " + pt.Object
		}
		return pt

	case "pytest", "vitest", "jest":
		pt.Category = toolCatTest
		pt.Icon = kubai.FlaskConical()
		pt.IsVerify = true
		if zh {
			pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
		} else {
			pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
		}
		pt.Object = cleanInlineCommandPreview(seg, 54)
		pt.Label = pt.VerbDone + " " + pt.Object
		if running {
			pt.Label = pt.VerbRunning + " " + pt.Object
		}
		return pt

	case "cargo", "npm", "pnpm", "yarn", "dotnet", "mvn", "gradle":
		joined := strings.ToLower(strings.Join(args, " "))
		if strings.HasPrefix(joined, "test") || strings.Contains(joined, " run test") {
			pt.Category = toolCatTest
			pt.Icon = kubai.FlaskConical()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
			} else {
				pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
			}
			pt.Object = cleanInlineCommandPreview(seg, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}
		if strings.HasPrefix(joined, "build") || strings.HasPrefix(joined, "check") || strings.HasPrefix(joined, "clippy") || strings.Contains(joined, " run build") || strings.HasPrefix(joined, "compile") {
			pt.Category = toolCatBuild
			pt.Icon = kubai.Hammer()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在编译", "编译"
			} else {
				pt.VerbRunning, pt.VerbDone = "Building", "Built"
			}
			pt.Object = cleanInlineCommandPreview(seg, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}

	case "python", "python3", "py", "node", "bun", "deno", "ruby", "perl":
		// Check `python -m pytest`
		if strings.Contains(strings.ToLower(seg), "-m pytest") || strings.Contains(strings.ToLower(seg), "-m unittest") {
			pt.Category = toolCatTest
			pt.Icon = kubai.FlaskConical()
			pt.IsVerify = true
			if zh {
				pt.VerbRunning, pt.VerbDone = "正在测试", "运行测试"
			} else {
				pt.VerbRunning, pt.VerbDone = "Testing", "Ran tests"
			}
			pt.Object = cleanInlineCommandPreview(seg, 54)
			pt.Label = pt.VerbDone + " " + pt.Object
			if running {
				pt.Label = pt.VerbRunning + " " + pt.Object
			}
			return pt
		}
		inline := false
		for _, a := range args {
			if a == "-e" || a == "-c" || a == "-" || strings.HasPrefix(a, "<<") {
				inline = true
				break
			}
		}
		if inline || strings.Contains(unwrapped, "\n") {
			pt.Category = toolCatScript
			pt.Icon = kubai.WandSparkles()
			chipName := tool
			if chipName == "python3" || chipName == "py" {
				chipName = "python"
			}
			pt.Chip = chipName
			touched := extractScriptTouchedFiles(unwrapped)
			pt.EditFiles = touched
			isWriteScript := pyFileWriteRe.MatchString(unwrapped)
			if isWriteScript && len(touched) > 0 {
				if zh {
					pt.VerbRunning, pt.VerbDone = "正在脚本修改", "脚本修改"
					if len(touched) == 1 {
						pt.Object = shortBasePath(touched[0].Path)
					} else {
						pt.Object = fmt.Sprintf("%d 个文件", len(touched))
					}
				} else {
					pt.VerbRunning, pt.VerbDone = "Script editing", "Script edited"
					if len(touched) == 1 {
						pt.Object = shortBasePath(touched[0].Path)
					} else {
						pt.Object = fmt.Sprintf("%d files", len(touched))
					}
				}
			} else if zh {
				pt.VerbRunning, pt.VerbDone = "正在运行脚本", "运行脚本"
				if len(touched) == 1 {
					pt.Object = shortBasePath(touched[0].Path)
				} else if len(touched) > 1 {
					pt.Object = fmt.Sprintf("%d 个文件", len(touched))
				}
			} else {
				pt.VerbRunning, pt.VerbDone = "Running script", "Ran script"
				if len(touched) == 1 {
					pt.Object = shortBasePath(touched[0].Path)
				} else if len(touched) > 1 {
					pt.Object = fmt.Sprintf("%d files", len(touched))
				}
			}
			if zh {
				if running {
					pt.Label = "正在运行 " + tool + " 脚本"
				} else {
					pt.Label = "运行 " + tool + " 脚本"
				}
			} else if running {
				pt.Label = "Running " + tool + " script"
			} else {
				pt.Label = "Ran " + tool + " script"
			}
			return pt
		}
	}

	// Default shell command
	compact := cleanInlineCommandPreview(seg, 52)
	pt.Object = compact
	if zh {
		if running {
			pt.Label = "正在运行 " + compact
		} else {
			pt.Label = "运行 " + compact
		}
	} else if running {
		pt.Label = "Running " + compact
	} else {
		pt.Label = "Ran " + compact
	}
	pt.Label = withMultiSuffix(pt.Label)
	attachMultiSub(&pt)
	return pt
}

func (s *desktop) runStateFor(runID string) domain.State {
	if runID == "" {
		return ""
	}
	if r, ok := s.run(runID); ok {
		return r.State
	}
	return ""
}

func (s *desktop) enrichToolResult(e domain.Entry, pt *parsedTool, isErr bool, exitCode *int) {
	if pt.IsRunning && !isErr && pt.Category != toolCatTest {
		return
	}
	zh := s.isZH()
	rawOut := platform.RepairMojibake(e.Text)

	if isErr {
		if benign, reason := classifyBenignNonZero(pt.Category, pt.RawCommand, rawOut, exitCode, zh); benign {
			pt.IsBenign = true
			pt.IsRealError = false
			pt.ResultText = reason
		} else {
			pt.IsRealError = true
		}
	}

	if pt.Category == toolCatTest {
		pt.TestInfo = parseTestOutputSummary(rawOut)
		if !pt.IsRunning && !pt.IsInterrupted {
			if pt.IsRealError {
				if len(pt.TestInfo.Failed) > 0 {
					if zh {
						if pt.TestInfo.Pass > 0 {
							pt.ResultText = fmt.Sprintf("%d 通过 · %d 失败", pt.TestInfo.Pass, len(pt.TestInfo.Failed))
						} else {
							pt.ResultText = fmt.Sprintf("%d 失败", len(pt.TestInfo.Failed))
						}
					} else {
						pt.ResultText = fmt.Sprintf("%d failed", len(pt.TestInfo.Failed))
					}
				} else if pt.TestInfo.Fail > 0 {
					if zh {
						pt.ResultText = fmt.Sprintf("%d 失败", pt.TestInfo.Fail)
					} else {
						pt.ResultText = fmt.Sprintf("%d failed", pt.TestInfo.Fail)
					}
				}
			} else if pt.TestInfo.Pass > 0 {
				if zh {
					pt.ResultText = fmt.Sprintf("%d 通过", pt.TestInfo.Pass)
				} else {
					pt.ResultText = fmt.Sprintf("%d passed", pt.TestInfo.Pass)
				}
			} else if zh {
				pt.ResultText = "通过"
			} else {
				pt.ResultText = "passed"
			}
		}
	} else if pt.Category == toolCatBuild && !pt.IsRunning && !pt.IsRealError && !pt.IsInterrupted {
		if zh {
			pt.ResultText = "通过"
		} else {
			pt.ResultText = "ok"
		}
	}

	// Lightweight right-side factual summary for settled read/search/list/git steps
	if !pt.IsRunning && !pt.IsRealError && !pt.IsBenign && !pt.IsInterrupted && pt.ResultText == "" {
		totalLines := e.OutputLines
		if totalLines == 0 && strings.TrimSpace(rawOut) != "" {
			totalLines = countTextLines(rawOut)
		}
		switch pt.Category {
		case toolCatRead:
			if totalLines > 0 {
				if zh {
					pt.ResultText = fmt.Sprintf("%d 行", totalLines)
				} else {
					pt.ResultText = fmt.Sprintf("%d lines", totalLines)
				}
			}
		case toolCatSearch:
			if totalLines == 0 {
				if zh {
					pt.ResultText = "无匹配"
				} else {
					pt.ResultText = "0 hits"
				}
			} else if zh {
				pt.ResultText = fmt.Sprintf("%d 处命中", totalLines)
			} else {
				pt.ResultText = fmt.Sprintf("%d hits", totalLines)
			}
		case toolCatList:
			if totalLines > 0 {
				if zh {
					pt.ResultText = fmt.Sprintf("%d 项", totalLines)
				} else {
					pt.ResultText = fmt.Sprintf("%d items", totalLines)
				}
			}
		case toolCatGit:
			if totalLines == 0 && strings.Contains(strings.ToLower(pt.Object), "status") {
				if zh {
					pt.ResultText = "工作区干净"
				} else {
					pt.ResultText = "clean"
				}
			}
		}
	}

	if pt.IsRealError {
		pt.ErrorTitle, pt.ErrorKeyLines = extractErrorDetails(*pt, rawOut, zh)
	}
}

func (s *desktop) classifyToolEntry(e domain.Entry) parsedTool {
	runState := s.runStateFor(e.RunID)
	runLive := runState == domain.Dispatching || runState == domain.Running || runState == domain.Cancelling
	lang := s.prefs.Language
	if e.ID != "" && s.parsedToolCache != nil {
		if hit, ok := s.parsedToolCache[e.ID]; ok &&
			hit.runID == e.RunID && hit.runState == runState &&
			hit.title == e.Title && hit.status == e.Status && hit.text == e.Text &&
			hit.lang == lang && sameIntPtr(hit.exitCode, e.ExitCode) {
			return hit.parsed
		}
	}
	pt := s.classifyToolEntryUncached(e, runState, runLive)
	if e.ID != "" {
		if s.parsedToolCache == nil {
			s.parsedToolCache = make(map[string]cachedParsedTool, 64)
		} else if len(s.parsedToolCache) > 1024 {
			clear(s.parsedToolCache)
		}
		var ecCopy *int
		if e.ExitCode != nil {
			v := *e.ExitCode
			ecCopy = &v
		}
		s.parsedToolCache[e.ID] = cachedParsedTool{
			runID:    e.RunID,
			runState: runState,
			title:    e.Title,
			status:   e.Status,
			text:     e.Text,
			lang:     lang,
			exitCode: ecCopy,
			parsed:   pt,
		}
	}
	return pt
}

func (s *desktop) classifyToolEntryUncached(e domain.Entry, runState domain.State, runLive bool) parsedTool {
	title := strings.TrimSpace(e.Title)
	lowerStatus := strings.ToLower(strings.TrimSpace(e.Status))
	rawInFlight := lowerStatus == "inprogress" || lowerStatus == "running"
	running := runLive && rawInFlight
	interrupted := lowerStatus == "interrupted" || (!runLive && rawInFlight && runState != domain.Completed)
	exitCode := e.ExitCode
	if exitCode == nil {
		exitCode = parseExitCode(lowerStatus)
	}
	isErr := strings.HasPrefix(lowerStatus, "failed") || strings.HasPrefix(lowerStatus, "declined") || strings.HasPrefix(lowerStatus, "error")
	zh := s.isZH()

	// 0. Subagent / multi-agent delegation calls (Codex collab, Claude Agent/Task, AGY invoke_subagent/swarm, MCP delegate_task)
	if isSubagentToolEntry(e) {
		info := s.parseSubagentEntry(e)
		ic := kubai.Bot()
		switch info.Action {
		case subActionWait:
			ic = kubai.Clock()
		case subActionMessage:
			ic = kubai.MessageSquare()
		case subActionManage:
			ic = kubai.GitFork()
		}
		verbRun, verbDone := "正在委派", "委派"
		if !zh {
			verbRun, verbDone = "Delegating", "Delegated"
		}
		return parsedTool{
			Category:      toolCatSubagent,
			Icon:          ic,
			Label:         info.Role,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        info.Role,
			IsRunning:     info.IsRunning,
			IsInterrupted: info.IsInterrupted,
			IsRealError:   info.IsError,
			Duration:      entryDuration(e, time.Now(), info.IsRunning),
		}
	}

	// 1. Codex Shell commands (`Shell · ...`)
	if rawCmd, ok := strings.CutPrefix(title, "Shell · "); ok {
		pt := s.classifyShellCommand(rawCmd, running, exitCode)
		pt.IsInterrupted = interrupted
		pt.Duration = entryDuration(e, time.Now(), running)
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	// 2. File changes (`File changes` / `Edit` / `Write` / `edit_file`)
	lowerTitle := strings.ToLower(title)
	if title == "File changes" || lowerTitle == "edit" || lowerTitle == "write" || lowerTitle == "multiedit" ||
		lowerTitle == "edit_file" || lowerTitle == "write_file" || lowerTitle == "write_to_file" ||
		lowerTitle == "replace_file_content" || lowerTitle == "multi_replace_file_content" {
		stats := s.cachedEditStatsFor(e, title == "File changes")
		files := stats.files
		verbRun, verbDone := "正在编辑", "编辑"
		if !zh {
			verbRun, verbDone = "Editing", "Edited"
		}
		pt := parsedTool{
			Category:      toolCatEdit,
			Icon:          kubai.Pencil(),
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			EditFiles:     files,
			Added:         stats.added,
			Removed:       stats.removed,
			IsDiff:        stats.isDiff,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		switch len(files) {
		case 0:
			if zh {
				pt.Object = "文件"
				if running {
					pt.Label = "正在编辑文件"
				} else {
					pt.Label = "编辑文件"
				}
			} else {
				pt.Object = "file"
				if running {
					pt.Label = "Editing file"
				} else {
					pt.Label = "Edited file"
				}
			}
			if !running && strings.HasSuffix(e.Text, domain.TruncatedOutputSuffix) {
				pt.Label = "Edited (filename unavailable)"
				if zh {
					pt.Label = "已编辑（文件名未记录）"
				}
			}
		case 1:
			pt.FileKey = files[0].Path
			name := shortBasePath(files[0].Path)
			pt.Object = name
			if zh {
				if running {
					pt.Label = "正在编辑 " + name
				} else {
					pt.Label = "编辑 " + name
				}
			} else if running {
				pt.Label = "Editing " + name
			} else {
				pt.Label = "Edited " + name
			}
		default:
			pt.FileKey = files[0].Path
			if zh {
				pt.Object = fmt.Sprintf("%d 个文件", len(files))
				if running {
					pt.Label = fmt.Sprintf("正在编辑 %s 等 %d 个文件", shortBasePath(files[0].Path), len(files))
				} else {
					pt.Label = fmt.Sprintf("编辑 %s 等 %d 个文件", shortBasePath(files[0].Path), len(files))
				}
			} else {
				pt.Object = fmt.Sprintf("%d files", len(files))
				if running {
					pt.Label = fmt.Sprintf("Editing %d files", len(files))
				} else {
					pt.Label = fmt.Sprintf("Edited %d files", len(files))
				}
			}
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	// 3. Claude / AGY Read, Grep, Glob, Bash
	switch lowerTitle {
	case "read", "read_file", "view_file":
		fp := extractJSONField(e.Text, "file_path", "filePath", "path", "absolutePath", "targetFile", "uri")
		name := shortBasePath(fp)
		verbRun, verbDone := "正在读取", "读取"
		if !zh {
			verbRun, verbDone = "Reading", "Read"
		}
		lbl := s.tr("Read file")
		if name == "" && running {
			if zh {
				lbl = "正在读取文件"
			} else {
				lbl = "Reading file"
			}
		} else if name != "" {
			if running {
				lbl = verbRun + " " + name
			} else {
				lbl = verbDone + " " + name
			}
		}
		pt := parsedTool{
			Category:      toolCatRead,
			Icon:          kubai.BookOpen(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        name,
			ObjectSub:     extractLineRangeFromJSON(e.Text),
			FileKey:       fp,
			IsExplore:     true,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		if pt.Object == "" {
			if zh {
				pt.Object = "文件"
			} else {
				pt.Object = "file"
			}
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt

	case "grep", "grep_search", "search":
		pat := truncateInline(extractJSONField(e.Text, "pattern", "query"), 30)
		scope := compactPathTail(extractJSONField(e.Text, "path", "directory", "searchPath", "search_path"))
		verbRun, verbDone := "正在搜索", "搜索"
		if !zh {
			verbRun, verbDone = "Searching", "Searched"
		}
		lbl := s.tr("Searched codebase")
		if zh {
			verb := verbDone
			if running {
				verb = verbRun
			}
			switch {
			case pat != "" && scope != "":
				lbl = fmt.Sprintf("%s %q · %s", verb, pat, scope)
			case pat != "":
				lbl = fmt.Sprintf("%s %q", verb, pat)
			default:
				lbl = verb + "代码"
			}
		} else {
			verb := verbDone
			if running {
				verb = verbRun
			}
			if pat != "" {
				lbl = fmt.Sprintf("%s %q", verb, pat)
			}
		}
		pt := parsedTool{
			Category:      toolCatSearch,
			Icon:          kubai.Search(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        pat,
			ObjectSub:     scope,
			IsExplore:     true,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt

	case "glob", "find", "find_by_name", "ls", "list_dir":
		pat := truncateInline(extractJSONField(e.Text, "pattern", "path", "directory", "searchDirectory", "directoryPath"), 34)
		verbRun, verbDone := "正在列目录", "列目录"
		if !zh {
			verbRun, verbDone = "Listing", "Listed"
		}
		lbl := s.tr("Found files")
		if zh {
			verb := "查找文件"
			if running {
				verb = "正在查找文件"
			}
			lbl = strings.TrimSpace(verb + " " + pat)
		} else if pat != "" {
			lbl = "Found " + pat
		}
		pt := parsedTool{
			Category:      toolCatList,
			Icon:          kubai.Folder(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        pat,
			IsExplore:     true,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		if pt.Object == "" {
			pt.Object = "."
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt

	case "bash", "powershell", "run_command", "shell":
		if cmd := extractJSONField(e.Text, "command", "cmd", "commandLine", "command_line"); cmd != "" {
			pt := s.classifyShellCommand(cmd, running, exitCode)
			pt.IsInterrupted = interrupted
			pt.Duration = entryDuration(e, time.Now(), running)
			s.enrichToolResult(e, &pt, isErr, exitCode)
			return pt
		}
	}

	// 4. Web search / WebFetch / Image view & generation / Sleep / MCP
	if imgPath, ok := strings.CutPrefix(title, "Image · "); ok {
		name := shortBasePath(strings.TrimSpace(imgPath))
		verbRun, verbDone := "正在查看图片", "查看图片"
		if !zh {
			verbRun, verbDone = "Viewing image", "Viewed image"
		}
		lbl := s.tr("Viewed image")
		if name != "" {
			if zh {
				lbl = "查看图片 " + name
			} else {
				lbl = "Viewed " + name
			}
		}
		pt := parsedTool{
			Category:      toolCatImage,
			Icon:          kubai.Image(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        name,
			FileKey:       strings.TrimSpace(imgPath),
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "image generation" || lowerTitle == "image_generation" || lowerTitle == "generate_image" {
		verbRun, verbDone := "正在生成图片", "生成图片"
		if !zh {
			verbRun, verbDone = "Generating image", "Generated image"
		}
		lbl := s.tr("Generated image")
		if running {
			lbl = s.tr("Generating image…")
		}
		pt := parsedTool{
			Category:      toolCatImage,
			Icon:          kubai.Image(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "wait" {
		// Agent-targeted wait calls have already gone through the subagent parser.
		pt := parsedTool{
			Category:      toolCatWait,
			Icon:          kubai.Clock(),
			VerbRunning:   s.tr("Waiting"),
			VerbDone:      s.tr("Wait ended"),
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		pt.Label = pt.VerbDone
		if running {
			if run, ok := s.run(e.RunID); ok {
				if thread, ok := s.thread(run.ThreadID); ok && thread.Runtime == "dim" {
					pt.VerbRunning = s.tr("Waiting for a background task or a new message")
				}
			}
			pt.Label = pt.VerbRunning
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "sleep" {
		dur := strings.TrimSpace(e.Text)
		verbRun, verbDone := "正在等待", "等待"
		if !zh {
			verbRun, verbDone = "Waiting", "Waited"
		}
		lbl := s.tr("Waited")
		if running {
			lbl = s.tr("Waiting")
		}
		if dur != "" {
			lbl += " " + dur
		}
		return parsedTool{
			Category:      toolCatWait,
			Icon:          kubai.Clock(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        dur,
			IsRunning:     running,
			IsInterrupted: interrupted,
			IsRealError:   isErr,
			Duration:      entryDuration(e, time.Now(), running),
		}
	}
	if q, ok := strings.CutPrefix(title, "Web search"); ok {
		q = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(q), "·"))
		verbRun, verbDone := "正在搜索网页", "搜索网页"
		if !zh {
			verbRun, verbDone = "Searching web", "Web search"
		}
		lbl := s.tr("Web search")
		if q != "" {
			lbl += " · " + truncateInline(q, 38)
		}
		pt := parsedTool{
			Category:      toolCatWeb,
			Icon:          kubai.Globe(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        truncateInline(q, 42),
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}
	if lowerTitle == "webfetch" || lowerTitle == "web_fetch" || lowerTitle == "search_web" || lowerTitle == "websearch" || lowerTitle == "web_search" {
		u := truncateInline(extractJSONField(e.Text, "url", "uri", "query"), 44)
		verbRun, verbDone := "正在抓取", "抓取"
		if lowerTitle == "search_web" || lowerTitle == "websearch" || lowerTitle == "web_search" {
			verbRun, verbDone = "正在搜索网页", "搜索网页"
		}
		if !zh {
			verbRun, verbDone = "Fetching", "Fetched"
			if lowerTitle == "search_web" {
				verbRun, verbDone = "Searching web", "Web search"
			}
		}
		lbl := s.tr("Fetched page")
		if u != "" {
			lbl = lbl + " · " + u
		}
		pt := parsedTool{
			Category:      toolCatWeb,
			Icon:          kubai.Globe(),
			Label:         lbl,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        u,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	if computerPT, ok := s.classifyComputerMCPTool(title, e, running, interrupted, isErr, exitCode); ok {
		return computerPT
	}
	if collabPT, ok := s.classifyWorkspaceMCPTool(title, e, running, interrupted, isErr, exitCode); ok {
		return collabPT
	}

	if mcpObj, isMCP := formatMCPObjectTitle(title); isMCP {
		verbRun, verbDone := "正在调用", "调用"
		if !zh {
			verbRun, verbDone = "Calling", "Called"
		}
		pt := parsedTool{
			Category:      toolCatMCP,
			Icon:          kubai.Plug(),
			Label:         mcpObj,
			VerbRunning:   verbRun,
			VerbDone:      verbDone,
			Object:        mcpObj,
			IsRunning:     running,
			IsInterrupted: interrupted,
			ExitCode:      exitCode,
			Duration:      entryDuration(e, time.Now(), running),
		}
		s.enrichToolResult(e, &pt, isErr, exitCode)
		return pt
	}

	if title == "" {
		title = s.tr("Tool output")
	}
	verbRun, verbDone := "正在执行", "执行"
	if !zh {
		verbRun, verbDone = "Running", "Ran"
	}
	pt := parsedTool{
		Category:      toolCatTool,
		Icon:          kubai.Plug(),
		Label:         s.tr(title),
		VerbRunning:   verbRun,
		VerbDone:      verbDone,
		Object:        s.tr(title),
		IsRunning:     running,
		IsInterrupted: interrupted,
		ExitCode:      exitCode,
		Duration:      entryDuration(e, time.Now(), running),
	}
	s.enrichToolResult(e, &pt, isErr, exitCode)
	return pt
}

func (s *desktop) summarizeToolGroup(parsed []parsedTool) (label string, icon *ui.SVG, totalAdded int, totalRemoved int, interruptedCount int) {
	if len(parsed) == 0 {
		return s.tr("Tool activity"), kubai.Plug(), 0, 0, 0
	}
	icon = parsed[0].Icon
	counts := map[toolCategory]int{}
	distinctFiles := map[toolCategory]map[string]struct{}{}
	for _, pt := range parsed {
		if pt.IsInterrupted {
			interruptedCount++
		}
		if pt.Category == toolCatEdit {
			totalAdded += pt.Added
			totalRemoved += pt.Removed
			if len(pt.EditFiles) > 0 {
				if distinctFiles[toolCatEdit] == nil {
					distinctFiles[toolCatEdit] = make(map[string]struct{}, len(pt.EditFiles))
				}
				for _, f := range pt.EditFiles {
					if key := normalizeEditFileKey(f.Path); key != "" {
						distinctFiles[toolCatEdit][key] = struct{}{}
					}
				}
				continue
			}
		}
		if pt.Category == toolCatRead && len(pt.ReadFiles) > 0 {
			if distinctFiles[toolCatRead] == nil {
				distinctFiles[toolCatRead] = make(map[string]struct{}, len(pt.ReadFiles))
			}
			for _, fp := range pt.ReadFiles {
				distinctFiles[toolCatRead][normalizeEditFileKey(fp)] = struct{}{}
			}
			continue
		}
		if (pt.Category == toolCatRead || pt.Category == toolCatEdit) && pt.FileKey != "" {
			if distinctFiles[pt.Category] == nil {
				distinctFiles[pt.Category] = make(map[string]struct{}, 4)
			}
			distinctFiles[pt.Category][normalizeEditFileKey(pt.FileKey)] = struct{}{}
			continue
		}
		cat := pt.Category
		switch cat {
		case toolCatWait:
			cat = toolCatTool
		case toolCatList:
			cat = toolCatSearch
		case toolCatGit, toolCatScript, toolCatBuild, toolCatTest:
			cat = toolCatCommand
		}
		counts[cat]++
	}
	for cat, set := range distinctFiles {
		counts[cat] += len(set)
	}

	zh := s.isZH()
	order := []toolCategory{toolCatSubagent, toolCatRead, toolCatSearch, toolCatEdit, toolCatCommand, toolCatWeb, toolCatMCP, toolCatImage, toolCatTool}
	var parts []string
	for _, cat := range order {
		n := counts[cat]
		if n <= 0 {
			continue
		}
		if zh {
			switch cat {
			case toolCatSubagent:
				parts = append(parts, fmt.Sprintf("调度了 %d 个子智能体", n))
			case toolCatRead:
				parts = append(parts, fmt.Sprintf("读取了 %d 个文件", n))
			case toolCatSearch:
				parts = append(parts, fmt.Sprintf("搜索了 %d 次", n))
			case toolCatEdit:
				parts = append(parts, fmt.Sprintf("编辑了 %d 个文件", n))
			case toolCatCommand:
				parts = append(parts, fmt.Sprintf("运行了 %d 条命令", n))
			case toolCatWeb:
				parts = append(parts, fmt.Sprintf("联网检索 %d 次", n))
			default:
				parts = append(parts, fmt.Sprintf("调用了 %d 次工具", n))
			}
		} else {
			plural := func(n int, sg, pl string) string {
				if n == 1 {
					return fmt.Sprintf("%d %s", n, sg)
				}
				return fmt.Sprintf("%d %s", n, pl)
			}
			switch cat {
			case toolCatSubagent:
				parts = append(parts, "Ran "+plural(n, "subagent", "subagents"))
			case toolCatRead:
				parts = append(parts, "Read "+plural(n, "file", "files"))
			case toolCatSearch:
				parts = append(parts, "Searched "+plural(n, "time", "times"))
			case toolCatEdit:
				parts = append(parts, "Edited "+plural(n, "file", "files"))
			case toolCatCommand:
				parts = append(parts, "Ran "+plural(n, "command", "commands"))
			case toolCatWeb:
				parts = append(parts, "Web searched "+plural(n, "time", "times"))
			default:
				parts = append(parts, "Used "+plural(n, "tool", "tools"))
			}
		}
	}
	sep := ", "
	if zh {
		sep = "、"
	}
	if len(parts) == 0 {
		return fmt.Sprintf("%s · %d", s.tr("Tool activity"), len(parsed)), icon, totalAdded, totalRemoved, interruptedCount
	}
	return strings.Join(parts, sep), icon, totalAdded, totalRemoved, interruptedCount
}

func (s *desktop) classifyComputerMCPTool(title string, e domain.Entry, running, interrupted, isErr bool, exitCode *int) (parsedTool, bool) {
	low := strings.ToLower(strings.TrimSpace(title))
	if !strings.Contains(low, domain.BuiltinComputerMCPID) && !strings.Contains(low, "vortex_computer") {
		return parsedTool{}, false
	}
	zh := s.isZH()
	isList := strings.Contains(low, "list_tools")
	innerTool := strings.TrimSpace(extractJSONField(e.Text, "name", "tool"))
	shotPath := strings.TrimSpace(extractJSONField(e.Text, "screenshot_out_file"))

	icon := kubai.Monitor()
	var verbRun, verbDone, obj string
	if isList {
		if zh {
			verbRun, verbDone, obj = "正在查询桌面能力", "查询桌面能力", domain.BuiltinComputerMCPID
		} else {
			verbRun, verbDone, obj = "Listing desktop tools", "Listed desktop tools", domain.BuiltinComputerMCPID
		}
	} else {
		target := firstNonEmptyStr(
			extractJSONField(e.Text, "app_name", "process_name", "bundle_id", "query", "key"),
			truncateInline(extractJSONField(e.Text, "text", "value"), 28),
		)
		if target == "" {
			if wid := extractJSONField(e.Text, "window_id"); wid != "" {
				target = "window #" + wid
			}
		}
		switch innerTool {
		case "status", "check_permissions":
			icon = kubai.ShieldCheck()
			if zh {
				verbRun, verbDone = "正在检查桌面驱动", "检查桌面驱动"
			} else {
				verbRun, verbDone = "Checking desktop driver", "Checked desktop driver"
			}
		case "list_windows", "list_apps", "get_accessibility_tree":
			icon = kubai.AppWindow()
			if zh {
				verbRun, verbDone = "正在查找窗口", "查找窗口"
			} else {
				verbRun, verbDone = "Listing windows", "Listed windows"
			}
		case "get_window_state", "get_desktop_state", "zoom":
			icon = kubai.Camera()
			if zh {
				verbRun, verbDone = "正在观察界面", "观察界面"
			} else {
				verbRun, verbDone = "Inspecting UI", "Inspected UI"
			}
		case "verify_state":
			icon = kubai.CheckCircle2()
			if zh {
				verbRun, verbDone = "正在验证界面状态", "验证界面状态"
			} else {
				verbRun, verbDone = "Verifying UI state", "Verified UI state"
			}
		case "click", "double_click", "right_click", "drag", "scroll", "move_cursor":
			icon = kubai.MousePointerClick()
			if zh {
				verbRun, verbDone = "正在操作桌面", "操作桌面"
			} else {
				verbRun, verbDone = "Controlling UI", "Controlled UI"
			}
		case "type_text", "set_value", "press_key", "hotkey":
			icon = kubai.Keyboard()
			if zh {
				verbRun, verbDone = "正在输入内容", "输入内容"
			} else {
				verbRun, verbDone = "Typing input", "Typed input"
			}
		case "launch_app":
			icon = kubai.Rocket()
			if zh {
				verbRun, verbDone = "正在启动应用", "启动应用"
			} else {
				verbRun, verbDone = "Launching app", "Launched app"
			}
		default:
			if zh {
				verbRun, verbDone = "正在控制桌面", "控制桌面"
			} else {
				verbRun, verbDone = "Automating desktop", "Automated desktop"
			}
		}
		if innerTool != "" && target != "" {
			obj = innerTool + " · " + target
		} else if innerTool != "" {
			obj = innerTool
		} else {
			obj = domain.BuiltinComputerMCPID
		}
	}

	lbl := verbDone
	if running {
		lbl = verbRun
	}
	if obj != "" {
		lbl = lbl + " · " + obj
	}
	pt := parsedTool{
		Category:      toolCatMCP,
		Icon:          icon,
		Label:         lbl,
		VerbRunning:   verbRun,
		VerbDone:      verbDone,
		Object:        obj,
		FileKey:       shotPath,
		IsRunning:     running,
		IsInterrupted: interrupted,
		ExitCode:      exitCode,
		Duration:      entryDuration(e, time.Now(), running),
	}
	s.enrichToolResult(e, &pt, isErr, exitCode)
	return pt, true
}

func (s *desktop) classifyWorkspaceMCPTool(title string, e domain.Entry, running, interrupted, isErr bool, exitCode *int) (parsedTool, bool) {
	low := strings.ToLower(strings.TrimSpace(title))
	isNativeAsk := low == "ask_question" || low == "askuserquestion" || low == "ask_user" ||
		low == "request_user_input" || low == "request_user_input_async" || low == "send_message_to_user_async"
	tool, isWorkspace := workspaceMCPToolName(title)
	var unwrappedArgs map[string]any
	if !isWorkspace {
		if tl, args, _, ok := unwrapAGYWorkspaceMCPCall(e); ok {
			isWorkspace = true
			tool = tl
			unwrappedArgs = args
		}
	}
	if !isWorkspace && !isNativeAsk {
		return parsedTool{}, false
	}
	zh := s.isZH()
	icon := kubai.Users()
	var verbRun, verbDone, obj string
	switch {
	case isNativeAsk || tool == "ask_user" || strings.Contains(low, "ask_user") || strings.Contains(low, "ask_question"):
		icon = kubai.CircleHelp()
		isAsyncAsk := low == "request_user_input_async" || low == "send_message_to_user_async"
		if zh {
			verbRun, verbDone = "正在等待你的回答", "向你提问"
			if isAsyncAsk {
				verbRun = "正在发送异步提问"
			}
		} else {
			verbRun, verbDone = "Waiting for your answer", "Asked you a question"
			if isAsyncAsk {
				verbRun = "Sending async question"
			}
		}
		obj = truncateInline(extractAskQuestionLabel(e.Text), 36)
	case tool == "list_agents":
		icon = kubai.Bot()
		if zh {
			verbRun, verbDone = "正在查看可用智能体与模型", "查看可用智能体与模型"
		} else {
			verbRun, verbDone = "Listing available agents", "Listed available agents"
		}
		if ag := strings.TrimSpace(jsonStringField(unwrappedArgs, "agent")); ag != "" {
			obj = ag
		} else if ag := extractJSONField(e.Text, "agent"); ag != "" {
			obj = ag
		}
	case tool == "subagent_status":
		icon = kubai.Bot()
		if zh {
			verbRun, verbDone = "正在查看子智能体状态", "查看子智能体状态"
		} else {
			verbRun, verbDone = "Checking subagent status", "Checked subagent status"
		}
	case tool == "subagent_wait":
		icon = kubai.Clock()
		if zh {
			verbRun, verbDone = "正在等待子智能体完成", "等待子智能体完成"
		} else {
			verbRun, verbDone = "Waiting for subagent", "Waited for subagent"
		}
	case tool == "subagent_cancel":
		icon = kubai.GitFork()
		if zh {
			verbRun, verbDone = "正在终止子智能体", "终止子智能体"
		} else {
			verbRun, verbDone = "Cancelling subagent", "Cancelled subagent"
		}
	case tool == "thread_list" || strings.Contains(low, "thread_list"):
		icon = kubai.Users()
		if zh {
			verbRun, verbDone = "正在查看同项目会话", "查看同项目会话"
		} else {
			verbRun, verbDone = "Listing project sessions", "Listed project sessions"
		}
	case tool == "session_claim_files" || strings.Contains(low, "session_claim_files"):
		icon = kubai.Lock()
		if zh {
			verbRun, verbDone = "正在锁定编辑文件", "锁定编辑文件"
		} else {
			verbRun, verbDone = "Claiming files", "Claimed files"
		}
		obj = truncateInline(extractJSONField(e.Text, "note"), 32)
	case tool == "session_release_files" || strings.Contains(low, "session_release_files"):
		icon = kubai.Unlock()
		if zh {
			verbRun, verbDone = "正在释放文件锁", "释放文件锁"
		} else {
			verbRun, verbDone = "Releasing file claims", "Released file claims"
		}
	case tool == "message_send" || strings.Contains(low, "message_send"):
		icon = kubai.MessageSquare()
		if zh {
			verbRun, verbDone = "正在向协作会话发消息", "向协作会话发消息"
		} else {
			verbRun, verbDone = "Messaging peer session", "Messaged peer session"
		}
		obj = truncateInline(extractJSONField(e.Text, "text"), 32)
	case tool == "session_messages" || strings.Contains(low, "session_messages"):
		icon = kubai.Inbox()
		if zh {
			verbRun, verbDone = "正在读取协作消息", "读取协作消息"
		} else {
			verbRun, verbDone = "Reading peer messages", "Read peer messages"
		}
	default:
		return parsedTool{}, false
	}
	lbl := verbDone
	if running {
		lbl = verbRun
	}
	if obj != "" {
		lbl = lbl + " · " + obj
	}
	pt := parsedTool{
		Category:      toolCatMCP,
		Icon:          icon,
		Label:         lbl,
		VerbRunning:   verbRun,
		VerbDone:      verbDone,
		Object:        obj,
		IsRunning:     running,
		IsInterrupted: interrupted,
		ExitCode:      exitCode,
		Duration:      entryDuration(e, time.Now(), running),
	}
	s.enrichToolResult(e, &pt, isErr, exitCode)
	return pt, true
}

func extractAskQuestionLabel(raw string) string {
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "{") {
			continue
		}
		var body struct {
			Questions []struct {
				Header   string `json:"header"`
				Question string `json:"question"`
				Title    string `json:"title"`
			} `json:"questions"`
			Message string `json:"message"`
		}
		if json.Unmarshal([]byte(line), &body) == nil {
			if len(body.Questions) > 0 {
				q := body.Questions[0]
				if h := strings.TrimSpace(q.Header); h != "" {
					return h
				}
				if qt := strings.TrimSpace(q.Question); qt != "" {
					return qt
				}
				if tt := strings.TrimSpace(q.Title); tt != "" {
					return tt
				}
			}
			if msg := strings.TrimSpace(body.Message); msg != "" {
				return msg
			}
		}
	}
	if q := extractJSONField(raw, "question"); q != "" {
		return q
	}
	if tt := extractJSONField(raw, "title"); tt != "" {
		return tt
	}
	return extractJSONField(raw, "message")
}

func firstNonEmptyStr(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}
