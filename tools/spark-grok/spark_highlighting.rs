// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

#[allow(dead_code, unused_imports)]
#[path = "pty_e2e/common.rs"]
mod common;

use common::*;

fn assert_spark_colors(harness: &mut PtyHarness, module: &str) {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        harness.update(Duration::from_millis(50));
        for row in harness.screen_styled() {
            let code: String = row.runs.iter().map(|run| run.text.as_str()).collect();
            if !code.contains(&format!("resource {module} do")) {
                continue;
            }

            let keyword = row
                .runs
                .iter()
                .find(|run| run.text.trim_end().ends_with("do"));
            let module = row.runs.iter().find(|run| run.text.contains(module));

            if let (Some(keyword), Some(module)) = (keyword, module)
                && keyword.fg.is_some()
                && module.fg.is_some()
                && keyword.fg != module.fg
            {
                eprintln!("Verified separate Spark block keyword and module colors on {code}");
                return;
            }
        }

        assert!(
            std::time::Instant::now() < deadline,
            "could not find syntax colors for {module}; screen:\n{}",
            harness.screen_contents()
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn highlights_spark_file_diffs_and_markdown_fences() {
    let content = ContentController::start()
        .await
        .expect("start local inference fixture");
    let file = content.home().join("sample.spark");
    std::fs::write(&file, "spark 1\nresource GrokFileProbe.Before do\nend\n")
        .expect("write Spark fixture");

    let _edit = expect_tool_turn(
        &content,
        "call_edit_spark",
        "search_replace",
        json!({
            "file_path": dunce::canonicalize(&file).expect("canonical Spark path"),
            "old_string": "resource GrokFileProbe.Before do",
            "new_string": "resource GrokFileProbe.After do"
        })
        .to_string(),
    );
    content.set_response(concat!(
        "~~~spark\nspark 1\nresource GrokFenceProbe.Post do\nend\n~~~\n\n",
        "~~~ash-spark\nspark 1\nresource GrokFenceAlias.Post do\nend\n~~~\n\n",
        "SPARK_RENDER_DONE"
    ));

    let binary = pager_binary().expect("resolve Grok Build");
    let mut harness = PtyHarness::spawn_with_content_in_dir(
        &binary,
        DEFAULT_ROWS,
        DEFAULT_COLS,
        &content,
        &["--trust", "--tools", "search_replace"],
        Some(content.home()),
    )
    .expect("spawn Grok Build");

    harness
        .wait_for_text(WELCOME_SCREEN_SENTINEL, WELCOME_TIMEOUT)
        .expect("welcome");
    harness
        .inject_keys(format!("{PROMPT}\r").as_bytes())
        .expect("send prompt");
    harness
        .wait_for_text("3 (○) Yes", Duration::from_secs(30))
        .expect("edit permission prompt");
    harness
        .inject_keys(b"3")
        .expect("approve the temporary file edit");
    harness
        .wait_for_text("SPARK_RENDER_DONE", Duration::from_secs(30))
        .expect("render transcript");

    assert_eq!(
        std::fs::read_to_string(&file).expect("read edited Spark fixture"),
        "spark 1\nresource GrokFileProbe.After do\nend\n"
    );
    assert_spark_colors(&mut harness, "GrokFileProbe.After");
    assert_spark_colors(&mut harness, "GrokFenceProbe.Post");
    assert_spark_colors(&mut harness, "GrokFenceAlias.Post");
    harness.quit().expect("quit Grok Build");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires ASH_SPARK_CHECKOUT with compiled Mix dependencies"]
async fn reports_spark_diagnostics_after_edit() {
    let checkout = std::path::PathBuf::from(
        std::env::var_os("ASH_SPARK_CHECKOUT").expect("set ASH_SPARK_CHECKOUT to the Ash checkout"),
    );
    let checkout = dunce::canonicalize(checkout).expect("canonical Ash checkout");
    let temporary = checkout.join("tmp");
    std::fs::create_dir_all(&temporary).expect("create test fixture directory");
    let workspace = tempfile::tempdir_in(temporary).expect("create isolated Spark fixture");
    let file = workspace.path().join("diagnostics.spark");
    std::fs::write(
        &file,
        concat!(
            "spark 1\n",
            "resource GrokDiagnostics.Post do\n",
            "  domain GrokDiagnostics\n",
            "  storage ets\n",
            "  attributes do\n",
            "    uuid_primary_key :id\n",
            "    attribute :version, :integer, description: \"Pipeline counter.\"\n",
            "  end\n",
            "  pipelines do\n",
            "    pipeline :live, description: \"Selected\"\n",
            "    pipeline :other\n",
            "  end\n",
            "  actions do\n",
            "    create :publish do\n",
            "      pipe_through :live\n",
            "    end\n",
            "  end\n",
            "end\n"
        ),
    )
    .expect("write Spark fixture");

    let content = ContentController::start()
        .await
        .expect("start local inference fixture");
    let hover_args =
        json!({"operation": "hover", "file_path": &file, "line": 6, "character": 17}).to_string();
    let warmup = expect_tool_turn(&content, "call_open_spark", "lsp", hover_args.clone());
    let _edit = expect_tool_turn(
        &content,
        "call_edit_spark",
        "search_replace",
        json!({
            "file_path": &file,
            "old_string": "pipeline :live",
            "new_string": "pipeline :other"
        })
        .to_string(),
    );
    let _hover = expect_tool_turn(&content, "call_hover_spark", "lsp", hover_args);
    content.set_response("SPARK_DIAGNOSTICS_DONE");

    let binary = pager_binary().expect("resolve Grok Build");
    let path = std::env::var("PATH").expect("PATH must contain node and mix");
    let mix_home = std::env::var("MIX_HOME").unwrap_or_else(|_| {
        let home = std::env::var("HOME").expect("set MIX_HOME or HOME");
        format!("{home}/.mix")
    });
    let mix_environment: Vec<_> = [
        "MIX_ENV",
        "MIX_ARCHIVES",
        "HEX_OFFLINE",
        "MIX_OS_CONCURRENCY_LOCK",
    ]
    .into_iter()
    .filter_map(|key| std::env::var(key).ok().map(|value| (key, value)))
    .collect();
    let mut overrides = vec![
        ("PATH", path.as_str()),
        ("GROK_LSP_TOOLS", "1"),
        ("MIX_HOME", &mix_home),
    ];
    overrides.extend(
        mix_environment
            .iter()
            .map(|(key, value)| (*key, value.as_str())),
    );
    let mut harness = PtyHarness::spawn_with_content_env_in_dir(
        &binary,
        DEFAULT_ROWS,
        DEFAULT_COLS,
        &content,
        &["--trust", "--tools", "search_replace,lsp"],
        &overrides,
        Some(&checkout),
    )
    .expect("spawn Grok Build");

    harness
        .wait_for_text(WELCOME_SCREEN_SENTINEL, WELCOME_TIMEOUT)
        .expect("welcome");
    harness
        .inject_keys(format!("{PROMPT}\r").as_bytes())
        .expect("send prompt");
    harness
        .wait_for_text("3 (○) Yes", Duration::from_secs(30))
        .expect("edit permission prompt");
    harness
        .inject_keys(b"3")
        .expect("approve the isolated fixture edit");
    harness
        .wait_for_text("SPARK_DIAGNOSTICS_DONE", Duration::from_secs(30))
        .expect("complete edit and hover");

    warmup.assert_satisfied();
    let diagnostics = content
        .requests()
        .into_iter()
        .flat_map(|request| request.tool_results().into_values())
        .chain(all_user_message_blobs(&content))
        .filter(|message| message.contains("<lsp-diagnostics>"))
        .collect::<Vec<_>>()
        .join("\n");
    let hover = content
        .requests()
        .iter()
        .find_map(|request| request.tool_results().remove("call_hover_spark"))
        .expect("Grok hover result");
    assert!(
        diagnostics.contains("error[L15]: Action `publish` references pipeline `live`"),
        "expected the Spark error; diagnostics: {diagnostics}; hover: {hover}"
    );
    assert!(
        diagnostics.contains("warn[L11]: Duplicate pipeline `:other`"),
        "expected the Spark warning; diagnostics: {diagnostics}"
    );
    assert!(
        hover.contains("Pipeline counter."),
        "unexpected hover: {hover}"
    );
    harness.quit().expect("quit Grok Build");
}
