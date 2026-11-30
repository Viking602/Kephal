package ui

import (
	"context"
	"testing"

	"vortex/internal/workspace/webcheck"
)

func TestRenderMermaidER(t *testing.T) {
	if _, err := webcheck.FindChrome(); err != nil {
		t.Skip(err)
	}
	const source = `erDiagram
    metadata_asset_dict_project ||--o{ metadata_asset_project_contract_rel : "1:N 项目合同"
    metadata_asset_dict_project {
        bigint id PK
        string code UK
        string project_type "lease/self_purchase/maintenance/line/monitor/other"
        string signing_mode "一次一年/自动续展"
    }
    metadata_asset_project_contract_rel {
        bigint id PK
        bigint project_id FK
    }
`
	bitmap, err := renderMermaid(context.Background(), source, false)
	if err != nil {
		t.Fatal(err)
	}
	width, height := bitmap.Size()
	if width < 200 || height < 150 {
		t.Fatalf("ER preview dimensions = %d × %d", width, height)
	}
}
