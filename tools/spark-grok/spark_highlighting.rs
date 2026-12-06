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
