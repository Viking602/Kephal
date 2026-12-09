//go:build windows

package platform

import (
	"strings"
	"testing"
)

func TestRepairMojibake_RecoversWindowsPowerShellCP936(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want string
	}{
		{
			name: "short_heading_with_pua",
			in:   "## 鍚\ue21a姩",
			want: "## 启动",
		},
		{
			name: "pure_gbk_no_pua",
			in:   "娴嬭瘯 浣犲ソ涓栫晫",
			want: "测试 你好世界",
		},
		{
			name: "real_readme_paragraph_with_pua_and_euro",
			in:   "鐢?Go 鍜?MyGo 鏋勫缓鐨勬湰鍦板\ue63f Agent 寮€鍙戝伐浣滃彴銆傛\ue511闈㈢晫闈㈤€氳繃鏈\ue100湴 IPC 杩炴帴 daemon銆傚叧闂\ue160獥鍙ｅ悗锛宒aemon 缁х画杩愯\ue511浼氳瘽銆侀獙璇佸拰缁堢\ue06c銆?",
			want: "?Go ?MyGo 构建的本地多 Agent 开发工作台。桌面界面通过本地 IPC 连接 daemon。关闭窗口后，daemon 继续运行会话、验证和终端?",
		},
		{
			name: "real_readme_link_without_pua",
			in:   "瑙?[楠屾敹璁板綍](docs/acceptance.md)銆?",
			want: "?[验收记录](docs/acceptance.md)?",
		},
		{
			name: "multiline_mixed_ascii_and_mojibake",
			in:   "# kephal\r\n\r\n## 鍚\ue21a姩\r\ngo build -o bin/kephal.exe ./cmd/kephal\r\n",
			want: "# kephal\r\n\r\n## 启动\r\ngo build -o bin/kephal.exe ./cmd/kephal\r\n",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := RepairMojibake(tc.in)
			if got != tc.want {
				t.Fatalf("RepairMojibake(%q)\n got: %q\nwant: %q", tc.in, got, tc.want)
			}
		})
	}
}

func TestRepairMojibake_PreservesValidText(t *testing.T) {
	validSamples := []string{
		"",
		"plain ASCII command output\nexit code 0",
		"用 Go 和 MyGo 构建的本地多 Agent 开发工作台。桌面界面通过本地 IPC 连接 daemon。",
		"## 启动\n1. 在设置中确认运行时能被检测到，再导入一个已有提交的 Git 目录。\n",
		"子代理回复「你好」。运行了 21 条命令 · 313 tok/s",
		"测试 你好世界 中文乱码修复验证 100% 通过！",
		"Mixed €120 欧元价格 and 日本語テスト and 한국어 and 🚀 emoji ✓",
		"func main() { fmt.Println(\"工作区概览 · 变更 0\") }",
	}
	for _, sample := range validSamples {
		if got := RepairMojibake(sample); got != sample {
			t.Fatalf("valid text was modified!\n  in: %q\n got: %q", sample, got)
		}
	}

	// Ensure idempotence on repaired text.
	corrupted := strings.Join([]string{
		"## 鍚\ue21a姩",
		"1. 鍦ㄨ\ue195缃\ue1bb腑纭\ue1bf\ue17b杩愯\ue511鏃惰兘琚\ue0a3\ue5c5娴嬪埌锛屽啀瀵煎叆涓€涓\ue044凡鏈夋彁浜ょ殑 Git 鐩\ue1bc綍銆?",
		"瑙?[楠屾敹璁板綍](docs/acceptance.md)銆?",
	}, "\n")
	once := RepairMojibake(corrupted)
	twice := RepairMojibake(once)
	if once != twice {
		t.Fatalf("RepairMojibake is not idempotent:\n once: %q\ntwice: %q", once, twice)
	}
}
