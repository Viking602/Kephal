package engine

import "testing"

func TestUTF16OffsetForRune(t *testing.T) {
	cases := []struct {
		text    string
		runeIdx int
		want    uint32
	}{
		{"", 0, 0},
		{"nihao", 0, 0},
		{"nihao", 3, 3},
		{"nihao", 99, 5},
		{"你好世界", 2, 2},
		{"你😀好", 1, 1},
		{"你😀好", 2, 3}, // emoji uses 2 UTF-16 code units (surrogate pair)
		{"你😀好", 3, 4},
		{"你好", -1, 0},
	}
	for _, tc := range cases {
		if got := utf16OffsetForRune(tc.text, tc.runeIdx); got != tc.want {
			t.Errorf("utf16OffsetForRune(%q, %d) = %d, want %d", tc.text, tc.runeIdx, got, tc.want)
		}
	}
}
