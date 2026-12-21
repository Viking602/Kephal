const std = @import("std");
const t = std.testing;
const config = @import("mod.zig");
const Daemon = @import("../core/actor.zig").Daemon;
const Str = []const u8;

fn read(tmp: *t.TmpDir, file: Str) ![]u8 {
    return tmp.dir.readFileAlloc(t.io, file, t.allocator, .limited(8 << 20));
}

fn contains(raw: Str, needle: Str) bool {
    return std.mem.indexOf(u8, raw, needle) != null;
}

fn invoke(d: *Daemon, method: Str, input: Str) !void {
    const result = try d.dispatchRpc(method, "", input, false);
    result.deinit(t.allocator);
}

const legacy =
    \\{"notifications":{"future_flag":42},"x-extra":1,"runtimes":{"pi":{"mode":"full-access","env":[{"key":"FOO","value":"bar"}]}},"model_providers":[{"id":"z","models":[{"id":"m","enabled":true,"unknown":3}]},{"id":"a","models":[]}],"sandbox":{"backend":"none","projects":{"/repo":{"backend":"docker"},"/path-only":{"backend":"podman"}}}}
;
const ext =
    \\{"version":1,"project_overrides":{"/repo":{"skills":{"x":false}}},"clean_startup":true}
;
const records =
    \\[{"ID":"repo-id","Path":"/repo"}]
;

test "settings v2: read-only loading, migration, shared project file, order and lossless restart" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = legacy });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "extensions.json", .data = ext });
    const before = try config.load(a, dir, null);
    defer a.free(before);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config", .{}));
    const migrated = try config.load(a, dir, records);
    defer a.free(migrated);
    try t.expectEqualStrings(before, migrated);
    const index = try read(&tmp, "settings.json");
    defer a.free(index);
    try t.expect(contains(index, "\"providers\":[\"z\",\"a\"]"));
    try t.expect(!contains(index, "model_providers") and !contains(index, "env") and !contains(index, "/repo"));
    const saved = try read(&tmp, "settings.json.v1.bak");
    defer a.free(saved);
    try t.expectEqualStrings(legacy, saved);
    const saved_ext = try read(&tmp, "extensions.json.v1.bak");
    defer a.free(saved_ext);
    try t.expectEqualStrings(ext, saved_ext);
    const project = try read(&tmp, "config/projects/repo-id.json");
    defer a.free(project);
    try t.expect(contains(project, "\"skills\":{\"x\":false}") and contains(project, "docker"));
    const sb = try read(&tmp, "config/sandbox.json");
    defer a.free(sb);
    try t.expect(contains(sb, "podman") and !contains(sb, "docker"));
    const restarted = try config.load(a, dir, records);
    defer a.free(restarted);
    try t.expect(contains(restarted, "\"unknown\":3") and contains(restarted, "\"x-extra\":1"));
    try t.expect(contains(restarted, "\"/repo\":{\"backend\":\"docker\"}") and !contains(restarted, "$project"));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const extensions = (try config.loadExtensions(arena.allocator(), dir)).?;
    const raw = try std.json.Stringify.valueAlloc(a, extensions, .{});
    defer a.free(raw);
    try t.expectEqualStrings(ext, raw);
}

test "settings v2: only addressed providers are opened, global patches keep unknown fields and runtime env" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = legacy });
    {
        const d = try Daemon.init(a, dir, "test", "test", "test");
        defer d.deinit();
        d.last_full_probe_ms = 123;
        const result = try d.dispatchRpc("settings.patch", "test-notify", "{\"notifications\":{\"mute_sound\":true}}", false);
        defer result.deinit(a);
        try t.expectEqualStrings("{\"probe\":false,\"quotas\":false}", result.body);
        try t.expectEqual(@as(?i64, 123), d.last_full_probe_ms);
        try t.expect(contains(d.settings_json, "\"future_flag\":42"));
        try invoke(d, "runtimes.save", "{\"id\":\"Pi\",\"config\":{\"model\":\"new\"}}");
        try t.expect(d.last_full_probe_ms == null);
        try t.expect(contains(d.settings_json, "\"value\":\"bar\""));
        // Make reads of a different provider fail while editing z.
        try tmp.dir.rename("config/providers/a.json", tmp.dir, "parked", t.io);
        try tmp.dir.createDir(t.io, "config/providers/a.json", .default_dir);
        try invoke(d, "providers.save", "{\"id\":\"z\",\"enabled\":true,\"agents\":[\"agy\",\"pi\"]}");
        try tmp.dir.deleteDir(t.io, "config/providers/a.json");
        try tmp.dir.rename("parked", tmp.dir, "config/providers/a.json", t.io);
        try t.expect(contains(d.settings_json, "\"agents\":[\"pi\"]"));
        try t.expectError(error.InvalidParams, invoke(d, "settings.save", d.settings_json));
        try t.expectError(error.InvalidRuntimeId, invoke(d, "runtimes.save", "{\"id\":\"typo\",\"config\":{}}"));
        try tmp.dir.deleteFile(t.io, "config/providers/a.json");
        try invoke(d, "providers.delete", "{\"id\":\"a\"}");
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config/providers/a.json", .{}));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config/providers/a.json.bak", .{}));
        try t.expectError(error.InvalidConfigSection, invoke(d, "settings.patch", "{\"model_providers\":[]}"));
        try t.expectError(error.DuplicateProviderId, invoke(d, "providers.save", "{\"id\":\"Z\"}"));
        try t.expectError(error.DuplicateProviderId, invoke(d, "settings.save", "{\"model_providers\":[{\"id\":\"Z\"}]}"));
        try invoke(d, "providers.save", "{\"id\":\"ENCODED-demo\"}");
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config/providers/ENCODED-demo.json", .{}));
        try invoke(d, "providers.delete", "{\"id\":\"ENCODED-demo\"}");
        try t.expectError(error.InvalidParams, invoke(d, "settings.patch", "{\"notifications\":{\"mute_sound\":\"yes\"}}"));
        try t.expectError(error.InvalidParams, invoke(d, "runtimes.save", "{\"id\":\"pi\",\"config\":{\"env\":{}}}"));
        try t.expectError(error.InvalidParams, invoke(d, "providers.save", "{\"id\":\"z\",\"models\":[{\"enabled\":\"yes\"}]}"));
    }
    const s = try config.load(a, dir, null);
    defer a.free(s);
    for ([_]Str{ "future_flag", "mute_sound", "unknown", "\"model\":\"new\"", "\"value\":\"bar\"", "\"agents\":[\"pi\"]" }) |part| try t.expect(contains(s, part));
}

test "settings v2: failed persistence leaves the old actor state and files installed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "test", "test", "test");
    defer d.deinit();
    try invoke(d, "settings.patch", "{\"notifications\":{\"mute_sound\":true}}");
    const prior = try d.snapshotSettingsJsonAlloc();
    defer a.free(prior);
    const index = try read(&tmp, "settings.json");
    defer a.free(index);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/providers", .data = "blocked" });
    try t.expectError(error.NotDir, invoke(d, "providers.save", "{\"id\":\"blocked\"}"));
    try t.expectEqualStrings(prior, d.settings_json);
    const after = try read(&tmp, "settings.json");
    defer a.free(after);
    try t.expectEqualStrings(index, after);
}

test "project icon survives archive and restore until explicitly reset" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const d = try Daemon.init(a, dir, "test", "test", "test");
    defer d.deinit();
    try d.store.upsertProject("repo", dir, "{\"ID\":\"repo\",\"Name\":\"repo\"}");
    try invoke(d, "project.update",
        \\{"ProjectID":"repo","Icon":{"kind":"lucide","name":"rocket","color":"rose"}}
    );
    try invoke(d, "project.update", "{\"ProjectID\":\"repo\",\"Archived\":true}");
    const restored = try d.dispatchRpc("project.update", "", "{\"ProjectID\":\"repo\",\"Archived\":false}", false);
    defer restored.deinit(a);
    try t.expect(contains(restored.body, "\"Archived\":false"));
    try t.expect(contains(restored.body, "\"name\":\"rocket\"") and contains(restored.body, "\"color\":\"rose\""));
    try invoke(d, "project.update", "{\"ProjectID\":\"repo\",\"ResetIcon\":true}");
    const reset = (try d.store.getProjectJsonAlloc("repo")).?;
    defer a.free(reset);
    try t.expect(!contains(reset, "\"Icon\""));
}

test "Codex persistent default survives settings restart and stays with its model" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const project = try std.json.Stringify.valueAlloc(a, .{ .ID = "astra", .Path = dir, .Name = "astra", .DefaultRuntime = "codex" }, .{});
    defer a.free(project);
    {
        const d = try Daemon.init(a, dir, "test", "test", "test");
        defer d.deinit();
        try d.store.upsertProject("astra", dir, project);
        try invoke(d, "runtimes.save",
            \\{"id":"codex","config":{"model":"gpt-6.3-astra","effort":"persistent"}}
        );
    }
    const d = try Daemon.init(a, dir, "test", "test", "test");
    defer d.deinit();
    const inherited = try d.dispatchRpc("thread.create", "", "{\"ProjectID\":\"astra\"}", false);
    defer inherited.deinit(a);
    try t.expect(contains(inherited.body, "\"Effort\":\"persistent\""));
    const other = try d.dispatchRpc("thread.create", "", "{\"ProjectID\":\"astra\",\"Model\":\"gpt-6.2-astra\"}", false);
    defer other.deinit(a);
    try t.expect(!contains(other.body, "persistent"));
    const probe = try a.dupe(u8,
        \\{"codex":{"Models":[{"id":"gpt-6.3-astra","efforts":["high"]}]}}
    );
    a.free(d.probe_json);
    d.probe_json = probe;
    const effective = try d.dispatchRpc("project.settings.get", "", "{\"project_id\":\"astra\"}", false);
    defer effective.deinit(a);
    try t.expect(!contains(effective.body, "persistent"));
    try invoke(d, "project.update", "{\"ProjectID\":\"astra\",\"DefaultModel\":\"gpt-6.2-sol\"}");
    const moved = try d.dispatchRpc("thread.create", "", "{\"ProjectID\":\"astra\"}", false);
    defer moved.deinit(a);
    try t.expect(!contains(moved.body, "persistent"));
}

test "settings v2: project sidecar selective reset, inheritance, explicit thread model and restart" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const pr = try std.json.Stringify.valueAlloc(a, .{ .ID = "proj", .Path = dir, .Name = "proj", .DefaultRuntime = "pi", .DefaultEffort = "high" }, .{});
    defer a.free(pr);
    {
        const d = try Daemon.init(a, dir, "test", "test", "test");
        defer d.deinit();
        try d.store.upsertProject("proj", dir, pr);
        try invoke(d, "runtimes.save", "{\"id\":\"pi\",\"config\":{\"model\":\"global\",\"effort\":\"low\"}}");
        const initial = try d.dispatchRpc("project.settings.get", "", "{\"project_id\":\"proj\"}", false);
        defer initial.deinit(a);
        try t.expect(contains(initial.body, "\"model\":\"global\"") and contains(initial.body, "\"effort\":\"high\""));
        try t.expect(contains(initial.body, "\"workspace_mode\":\"local\"") and contains(initial.body, "\"service_tier\":\"default\""));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config/projects/proj.json", .{}));
        try invoke(d, "project.update", "{\"ProjectID\":\"proj\",\"DefaultModel\":\"local\"}");
        try invoke(d, "project.settings.save", "{\"project_id\":\"proj\",\"sandbox\":{\"backend\":\"inherit\",\"project_read\":true},\"extensions\":{\"hooks\":{\"test\":false}}}");
        const th = try d.dispatchRpc("thread.create", "", "{\"ProjectID\":\"proj\"}", false);
        defer th.deinit(a);
        try t.expect(contains(th.body, "\"Runtime\":\"pi\"") and contains(th.body, "\"Model\":\"local\"") and contains(th.body, "\"Effort\":\"high\""));
        const other = try d.dispatchRpc("thread.create", "", "{\"ProjectID\":\"proj\",\"Model\":\"explicit\",\"Effort\":\"low\"}", false);
        defer other.deinit(a);
        try t.expect(contains(other.body, "\"Model\":\"explicit\"") and contains(other.body, "\"Effort\":\"low\""));
        try invoke(d, "runtimes.save", "{\"id\":\"claude\",\"config\":{\"model\":\"other\",\"effort\":\"medium\"}}");
        const switched = try d.dispatchRpc("thread.create", "", "{\"ProjectID\":\"proj\",\"Runtime\":\"claude\"}", false);
        defer switched.deinit(a);
        try t.expect(contains(switched.body, "\"Model\":\"other\"") and contains(switched.body, "\"Effort\":\"medium\""));
    }
    const d = try Daemon.init(a, dir, "test", "test", "test");
    defer d.deinit();
    const result = try d.dispatchRpc("project.settings.get", "", "{\"project_id\":\"proj\"}", false);
    defer result.deinit(a);
    try t.expect(contains(result.body, "\"project_read\":true") and contains(result.body, "\"test\":false"));
    try t.expectError(error.InvalidParams, invoke(d, "project.settings.reset", "{\"project_id\":\"proj\",\"sandbox\":false}"));
    try t.expectError(error.InvalidParams, invoke(d, "project.settings.save", "{\"project_id\":\"proj\",\"default_model\":\"wrong\",\"sandbox\":{}}"));
    try invoke(d, "project.settings.reset", "{\"project_id\":\"proj\",\"extensions\":true}");
    const remaining = try read(&tmp, "config/projects/proj.json");
    defer a.free(remaining);
    try t.expect(contains(remaining, "\"sandbox\"") and !contains(remaining, "extensions"));
    try invoke(d, "project.settings.reset", "{\"project_id\":\"proj\"}");
    try invoke(d, "project.settings.save", "{\"project_id\":\"proj\",\"sandbox\":{},\"extensions\":{}}");
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config/projects/proj.json", .{}));
    try t.expectError(error.InvalidProjectId, invoke(d, "project.settings.get", "{\"project_id\":\"../x\"}"));
    try t.expectError(error.NotFound, invoke(d, "project.settings.get", "{\"project_id\":\"other\"}"));
}

test "settings v2: recovery after interrupted commit and damaged provider" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = legacy });
    a.free(try config.load(a, dir, records));
    const provider = try read(&tmp, "config/providers/z.json");
    defer a.free(provider);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/providers/z.json", .data = "{cut" });
    const restored = try config.load(a, dir, records);
    defer a.free(restored);
    try t.expect(contains(restored, "\"unknown\":3"));
    const repaired = try read(&tmp, "config/providers/z.json");
    defer a.free(repaired);
    try t.expectEqualStrings(provider, repaired);
    const undo = try std.json.Stringify.valueAlloc(a, .{.{ .name = "config/providers/z.json", .bytes = provider }}, .{});
    defer a.free(undo);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/.settings-undo.json", .data = undo });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/providers/z.json", .data = "{\"id\":\"z\",\"name\":\"interrupted\"}" });
    a.free(try config.load(a, dir, records));
    const final = try read(&tmp, "config/providers/z.json");
    defer a.free(final);
    try t.expectEqualStrings(provider, final);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "config/.settings-undo.json", .{}));
}

test "settings v2: malformed legacy input and untrusted path references never overwrite local files" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "{bad" });
    try t.expectError(error.InvalidConfigFile, config.load(a, dir, records));
    const original = try read(&tmp, "settings.json");
    defer a.free(original);
    try t.expectEqualStrings("{bad", original);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "{\"schema_version\":2,\"config\":{\"projects_dir\":\"config/projects\",\"sandbox\":\"../other\"}}" });
    try t.expectError(error.InvalidConfigManifest, config.load(a, dir, records));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "{\"model_providers\":[{\"id\":\"../../bad\"}]}" });
    a.free(try config.load(a, dir, records));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "bad.json", .{}));
    const roundtrip = try config.load(a, dir, null);
    defer a.free(roundtrip);
    try t.expect(contains(roundtrip, "../../bad"));
}

test "settings v2: legacy file beyond the former 2 MiB limit still migrates" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const large = try a.alloc(u8, (2 << 20) + 1);
    defer a.free(large);
    @memset(large, 'x');
    const blob = try std.json.Stringify.valueAlloc(a, .{ .model_providers = &.{.{ .id = "large", .metadata = large }} }, .{});
    defer a.free(blob);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = blob });
    const migrated = try config.load(a, dir, records);
    defer a.free(migrated);
    const reloaded = try config.load(a, dir, null);
    defer a.free(reloaded);
    try t.expectEqualStrings(migrated, reloaded);
    const index = try read(&tmp, "settings.json");
    defer a.free(index);
    try t.expect(index.len < 200);
}
