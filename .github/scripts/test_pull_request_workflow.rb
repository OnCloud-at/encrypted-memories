require "minitest/autorun"
require "yaml"
require "open3"
require "tmpdir"
require "fileutils"
require "json"
require "timeout"
require "shellwords"

class PullRequestWorkflowTests < Minitest::Test
  WORKFLOWS = File.expand_path("../workflows", __dir__)
  REQUIRED_CHECKS = [
    "Repository hygiene", "Swift style", "Swift package tests", "iOS app tests",
    "Shared architecture", "macOS app shell", "iOS app shell", "iOS UI tests"
  ].freeze
  # The labels of the repository's self-hosted macOS runner (#1773).
  SELF_HOSTED_RUNNER = %w[self-hosted macOS ARM64 em-selfhosted-xl].freeze

  def setup
    @workflow = YAML.load_file(File.join(WORKFLOWS, "pull-request.yml"), aliases: true)
  end

  def evaluate(expression, context)
    return expression unless expression.is_a?(String)

    # These workflow expressions contain only context lookups and boolean operators.
    source = expression.sub(/\A\$\{\{\s*/, "").sub(/\s*\}\}\z/, "")
    source = source.gsub("always()", "true").gsub("cancelled()", context.fetch("cancelled()", false).inspect)
    source = source.gsub("success()", context.fetch("success()", true).inspect)
    source = source.gsub(/(?:github|inputs|runner|needs|steps)\.[a-z_.\-]+/) { |path| context.fetch(path, nil).inspect }
    eval(source)
  end

  def diff_steps
    @workflow.fetch("jobs").values.flat_map { |job| job.fetch("steps") }
      .select { |step| step.fetch("env", {}).key?("BASE_SHA") }
  end

  def test_queue_path_policy_never_skips_protected_or_unknown_paths
    script = File.expand_path("queue_path_policy.py", __dir__)
    paths = %w[.github/test.md scripts/test.md project.yml BuildSupport/test.md VendorPatches/test.md
               site/test.swift Wiki/test.swift unknown App/test.md docs/guide.md README.MD agents.md Claude.md
               CONTRIBUTING.md AGENTS.md CLAUDE.md PROJECT-TRAPS.md wiki/a.md Site/a.html Wiki/a.SWIFT]
    code = "import json,runpy,sys; f=runpy.run_path(sys.argv[1])['can_skip']; print(json.dumps([f(p) for p in json.load(sys.stdin)]))"
    result, status = Open3.capture2("python3", "-c", code, script, stdin_data: JSON.generate([[], *paths.map { |path| [path] }, *paths.map { |path| ["site/index.html", path] }]))
    assert status.success?
    assert_equal [false] * (1 + paths.length * 2), JSON.parse(result)
  end

  def test_policy_skip_requires_a_successful_decision_and_skipped_workers
    jobs = @workflow.fetch("jobs")
    decision = {"github.event_name" => "merge_group", "needs.queue-path-policy.result" => "success",
                "needs.queue-path-policy.outputs.run_macos" => "false",
                "needs.queue-path-policy.outputs.run_ui" => "false"}
    policy = jobs.fetch("queue-path-policy")
    assert_equal "${{ github.event_name == 'merge_group' }}", policy.fetch("if")
    step = policy.fetch("steps").find { |item| item["id"] == "policy" }
    assert_equal "${{ github.event.merge_group.base_sha }}", step.fetch("env").fetch("BASE_SHA")
    assert_equal "${{ github.event.merge_group.head_sha }}", step.fetch("env").fetch("HEAD_SHA")
    assert_equal "${{ github.token }}", step.fetch("env").fetch("GH_TOKEN")
    # An undeclared output is empty at run time, so the UI job would run again in the queue.
    assert_equal "${{ steps.policy.outputs.run_ui }}", policy.fetch("outputs").fetch("run_ui")
    workers = %w[package-verification ios-verification macos-verification]
    workers.each do |id|
      condition = jobs.fetch(id).fetch("if")
      refute evaluate(condition, decision), id
      assert evaluate(condition, decision.merge("needs.queue-path-policy.result" => "failure")), id
      assert evaluate(condition, decision.merge("needs.queue-path-policy.outputs.run_macos" => "true")), id
      assert evaluate(condition, decision.merge("github.event_name" => "workflow_dispatch")), id
    end
    # The UI worker reads only the UI verdict: a package-only entry (run_macos=true, run_ui=false)
    # skips it while every other macOS worker runs (issue #1134).
    ui_condition = jobs.fetch("ios-ui-verification").fetch("if")
    refute evaluate(ui_condition, decision), "ios-ui-verification"
    assert evaluate(ui_condition, decision.merge("needs.queue-path-policy.result" => "failure")), "ios-ui-verification"
    assert evaluate(ui_condition, decision.merge("needs.queue-path-policy.outputs.run_ui" => "true")), "ios-ui-verification"
    assert evaluate(ui_condition, decision.merge("github.event_name" => "workflow_dispatch")), "ios-ui-verification"
    package_only = decision.merge("needs.queue-path-policy.outputs.run_macos" => "true")
    workers.each { |id| assert evaluate(jobs.fetch(id).fetch("if"), package_only), id }
    refute evaluate(ui_condition, package_only), "ios-ui-verification"
    %w[code-quality package-tests architecture ios-app-tests ios-ui-tests macos-app-shell ios-app-shell].each do |id|
      job = jobs.fetch(id)
      skip = job.fetch("env").fetch("SKIP")
      assert evaluate(skip, decision), id
      refute evaluate(skip, decision.merge("needs.queue-path-policy.result" => "failure")), id
      refute evaluate(skip, decision.merge("github.event_name" => "workflow_dispatch")), id
      step = job.fetch("steps").fetch(0)
      assert_equal "${{ always() }}", step.fetch("if"), id
      env = step.fetch("env").keys.to_h { |key| [key, key.start_with?("WORKER_") ? "skipped" : "success"] }
      env["EVENT"] = "merge_group"
      env["SKIP"] = "true"
      output, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"))
      assert status.success?, id
      assert_includes output, "skipped by policy"
      env.keys.grep(/^WORKER_/).each do |key|
        failure = env.merge(key => "failure")
        _output, status = Open3.capture2e(failure, "bash", "-c", step.fetch("run"))
        refute status.success?, "#{id}: #{key}"
      end
      env["SKIP"] = "false"
      _output, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"))
      assert status.success?, id
      env.keys.grep(/RESULT$/).each do |key|
        next if id == "code-quality" && key == "LINUX_RESULT"
        _output, status = Open3.capture2e(env.merge(key => "failure"), "bash", "-c", step.fetch("run"))
        refute status.success?, "#{id}: #{key}"
      end
    end
    # A package-only queue entry skips only the iOS UI result job; every other required result
    # job keeps its run branch, and the UI verdict alone flips the UI result job back.
    %w[code-quality package-tests architecture ios-app-tests macos-app-shell ios-app-shell].each do |id|
      refute evaluate(jobs.fetch(id).fetch("env").fetch("SKIP"), package_only), id
    end
    assert evaluate(jobs.fetch("ios-ui-tests").fetch("env").fetch("SKIP"), package_only), "ios-ui-tests"
    refute evaluate(jobs.fetch("ios-ui-tests").fetch("env").fetch("SKIP"),
                    package_only.merge("needs.queue-path-policy.outputs.run_ui" => "true")), "ios-ui-tests"
  end

  def test_macos_worker_conditions_preserve_cancelled_status_check
    expected = "${{ !cancelled() && github.event_name != 'pull_request' && !(github.event_name == 'merge_group' && needs.queue-path-policy.result == 'success' && needs.queue-path-policy.outputs.run_macos == 'false') }}"
    %w[package-verification ios-verification macos-verification].each do |id|
      assert_equal expected, @workflow.fetch("jobs").fetch(id).fetch("if"), id
    end
    ui_expected = "${{ !cancelled() && github.event_name != 'pull_request' && !(github.event_name == 'merge_group' && needs.queue-path-policy.result == 'success' && needs.queue-path-policy.outputs.run_ui == 'false') }}"
    assert_equal ui_expected, @workflow.fetch("jobs").fetch("ios-ui-verification").fetch("if"), "ios-ui-verification"
  end

  def test_policy_step_reads_the_base_script_and_runs_all_when_missing
    step = @workflow.fetch("jobs").fetch("queue-path-policy").fetch("steps").find { |item| item["id"] == "policy" }
    Dir.mktmpdir do |directory|
      git = lambda do |*args|
        out, status = Open3.capture2e("git", *args, chdir: directory)
        assert status.success?, out
        out.strip
      end
      git.call("init", "-q")
      git.call("config", "user.name", "Test")
      git.call("config", "user.email", "test@example.invalid")
      File.write(File.join(directory, "initial"), "initial")
      git.call("add", ".")
      git.call("commit", "-qm", "without policy")
      missing_base = git.call("rev-parse", "HEAD")
      FileUtils.mkdir_p(File.join(directory, ".github/scripts"))
      script = File.join(directory, ".github/scripts/queue_path_policy.py")
      File.write(script, "import os\nopen(os.environ['GITHUB_OUTPUT'], 'a').write('run_macos=' + os.environ.get('POLICY_TEST_RESULT', 'true') + '\\n')\n")
      guard = File.join(directory, ".github/scripts/require_merge_queue.py")
      File.write(guard, "import json,os,sys\nif os.environ.get('OLD_READER'): print('unrecognized arguments: --require-allgreen', file=sys.stderr); sys.exit(2)\nsys.exit(0 if sys.argv[1:] == ['--require-allgreen', 'test/repo'] and os.environ.get('POLICY_STRATEGY') == 'ALLGREEN' else 1)\n")
      git.call("add", ".")
      git.call("commit", "-qm", "trusted policy")
      base = git.call("rev-parse", "HEAD")
      File.write(script, "import os\nopen(os.environ['GITHUB_OUTPUT'], 'a').write('run_macos=false\\n')\n")
      git.call("add", ".")
      git.call("commit", "-qm", "changed head policy")
      head = git.call("rev-parse", "HEAD")
      # A missing base ref and a base without the policy script fall back to running the macOS jobs and write
      # run_ui=false, because the queue runs no UI tests; the trusted base stub is older-style and writes only
      # its run_macos verdict.
      [["", "run_macos=true\nrun_ui=false\n"],
       [missing_base, "run_macos=true\nrun_ui=false\n"],
       [base, "run_macos=true\n"]].each do |ref, expected|
        output = File.join(directory, "output")
        File.write(output, "")
        env = {"BASE_SHA" => ref, "HEAD_SHA" => head, "GITHUB_OUTPUT" => output, "RUNNER_TEMP" => directory, "GITHUB_REPOSITORY" => "test/repo", "POLICY_STRATEGY" => "ALLGREEN"}
        text, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: directory)
        assert status.success?, text
        assert_equal expected, File.read(output), ref
        # The fallback names the local UI gate like the policy script does; the base stub prints nothing.
        assert_equal expected.include?("run_ui=false"), text.include?("local UI gate applies"), ref
      end
      # Only ALLGREEN reaches the base stub, which writes just its run_macos verdict; every other
      # strategy falls back, runs the macOS jobs and writes run_ui=false.
      [["ALLGREEN", "run_macos=false\n"],
       ["HEADGREEN", "run_macos=true\nrun_ui=false\n"],
       ["", "run_macos=true\nrun_ui=false\n"],
       ["UNAVAILABLE", "run_macos=true\nrun_ui=false\n"]].each do |strategy, expected|
        output = File.join(directory, "output")
        File.write(output, "")
        env = {"BASE_SHA" => base, "HEAD_SHA" => head, "GITHUB_OUTPUT" => output,
               "GITHUB_REPOSITORY" => "test/repo", "POLICY_STRATEGY" => strategy, "POLICY_TEST_RESULT" => "false"}
        text, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: directory)
        assert status.success?, text
        assert_equal expected, File.read(output), strategy
        assert_equal expected.include?("run_ui=false"), text.include?("local UI gate applies"), strategy
      end
      output = File.join(directory, "output")
      File.write(output, "")
      tree = git.call("rev-parse", "#{base}^{tree}")
      env = {"BASE_SHA" => tree, "HEAD_SHA" => head, "GITHUB_OUTPUT" => output,
             "GITHUB_REPOSITORY" => "test/repo", "POLICY_STRATEGY" => "ALLGREEN", "POLICY_TEST_RESULT" => "false"}
      text, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: directory)
      assert status.success?, text
      assert_equal "run_macos=true\nrun_ui=false\n", File.read(output), "tree base"
      output = File.join(directory, "output")
      File.write(output, "")
      env = {"BASE_SHA" => base, "HEAD_SHA" => head, "GITHUB_OUTPUT" => output,
             "GITHUB_REPOSITORY" => "test/repo", "POLICY_STRATEGY" => "ALLGREEN",
             "OLD_READER" => "1", "GH_TOKEN" => "synthetic-test-token"}
      text, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: directory)
      assert status.success?, text
      assert_equal "run_macos=true\nrun_ui=false\n", File.read(output)
      assert_includes text, "unrecognized arguments: --require-allgreen"
      refute_includes text, "synthetic-test-token"
      # A head checkout can contain names that shadow Python's standard library.
      File.write(script, File.read(File.expand_path("queue_path_policy.py", __dir__)))
      git.call("add", ".")
      git.call("commit", "-qm", "real policy")
      real_base = git.call("rev-parse", "HEAD")
      File.write(File.join(directory, "json.py"), "import sys; sys.exit(0)\n")
      File.write(File.join(directory, "subprocess.py"), "PIPE=1\nclass Result: stdout=b'Wiki/page\\x00'\ndef run(*args, **kwargs): return Result()\n")
      FileUtils.mkdir_p(File.join(directory, "App"))
      File.write(File.join(directory, "App/x.swift"), "change")
      git.call("add", ".")
      git.call("commit", "-qm", "shadow standard library")
      hostile_head = git.call("rev-parse", "HEAD")
      # The HEADGREEN row falls back to running everything; the ALLGREEN row runs the real base
      # script through python3 -I (the shadowing defenses hold), and its diff touches only the
      # macOS app, so the real script still skips the UI tests for it (issue #1134).
      [[base, "HEADGREEN", "run_macos=true\nrun_ui=false\n"],
       [real_base, "ALLGREEN", "run_macos=true\nrun_ui=false\n"]].each do |ref, strategy, expected|
        output = File.join(directory, "output")
        File.write(output, "")
        env = {"BASE_SHA" => ref, "HEAD_SHA" => hostile_head, "GITHUB_OUTPUT" => output,
               "GITHUB_REPOSITORY" => "test/repo", "POLICY_STRATEGY" => strategy,
               "POLICY_TEST_RESULT" => "false", "GH_TOKEN" => "synthetic-test-token"}
        text, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: directory)
        assert status.success?, text
        assert_equal expected, File.read(output), strategy
        refute_includes text, "synthetic-test-token"
      end
    end
  end

  def test_merge_queue_runs_all_required_checks
    assert_equal ["checks_requested"], (@workflow["on"] || @workflow.fetch(true)).fetch("merge_group").fetch("types")
    jobs = @workflow.fetch("jobs").values
    REQUIRED_CHECKS.each do |name|
      job = jobs.find { |candidate| candidate["name"] == name }
      refute_nil job, name
      assert job["if"].nil? || evaluate(job["if"], {"github.event_name" => "merge_group"}), name
    end
  end

  WORKER_JOBS = %w[
    repository-hygiene package-verification ios-verification ios-ui-verification macos-verification
    package-replacement ios-replacement macos-replacement
  ].freeze
  ALLOCATION_JOBS = %w[package-allocation ios-allocation macos-allocation].freeze
  WATCHDOG = "cancel-on-failure"
  # Stops a run whose merge-queue entry is gone (issue #717); it is a watchdog too, not a result job.
  SUPERSEDED_WATCHDOG = "cancel-superseded-run"
  # Runs only for pull requests, so the queue watchdog never waits for it; it is a worker, not a result job.
  PULL_REQUEST_ONLY_WORKERS = %w[swift-style-linux].freeze
  POLICY_JOB = "queue-path-policy"

  def watchdog
    @workflow.fetch("jobs").fetch(WATCHDOG)
  end

  def test_only_the_queue_watchdogs_may_write_actions_and_run_no_code_of_the_pull_request
    assert_equal({"contents" => "read"}, @workflow.fetch("permissions"))
    jobs = @workflow.fetch("jobs")
    jobs.each do |name, job|
      scopes = job.fetch("permissions", {})
      if name == WATCHDOG
        assert_equal({"actions" => "write"}, scopes, "the watchdog has no other scope, also no contents")
      elsif name == SUPERSEDED_WATCHDOG
        assert_equal({"actions" => "write", "contents" => "read"}, scopes,
                     "the superseded-run watchdog writes only actions and reads only contents")
      elsif ALLOCATION_JOBS.include?(name)
        assert_equal({"actions" => "read", "checks" => "read", "contents" => "read"}, scopes)
      else
        refute scopes.key?("actions"), "#{name} must not request an actions scope"
        assert_empty scopes.values - %w[read], "#{name} stays read-only"
      end
    end
    # Only inline shell: no checkout, no action, no script of the pull request.
    steps = watchdog.fetch("steps")
    assert_equal 1, steps.length
    assert_empty steps.first.keys - %w[name env run]
    refute_match(%r{\./|scripts/|\.github/|\bbash \S+\.sh|\bsource\b|\bcurl\b}, steps.first.fetch("run"))
    environment = {"GH_TOKEN" => "${{ github.token }}", "GH_REPO" => "${{ github.repository }}"}
    assert_equal environment, steps.first.fetch("env")
    # No result job waits for a watchdog, and no watchdog is a required check.
    [WATCHDOG, SUPERSEDED_WATCHDOG].each do |watchdog_id|
      jobs.each { |name, job| refute_includes Array(job["needs"]), watchdog_id, name }
      refute_includes REQUIRED_CHECKS, jobs.fetch(watchdog_id).fetch("name"), watchdog_id
    end
    assert_equal "ubuntu-24.04", watchdog.fetch("runs-on")
    # The longest finished queue run since the UI job left the queue took 146 minutes, because the macOS jobs wait
    # for a runner: the loop ends by itself before the job limit, which stays below the 360 minute check timeout
    # of the queue.
    limit = watchdog.fetch("timeout-minutes")
    assert_equal 240, limit, "The failure watchdog must keep its 240 minute job limit"
    deadline = watchdog.fetch("steps").first.fetch("run")[/deadline=\$\(\(SECONDS \+ (\d+)\)\)/, 1].to_i
    assert_equal 14100, deadline, "The failure watchdog loop must end after 14100 seconds"
    # One iteration of the loop can take up to 300 seconds of gh calls, so the loop must still end in time.
    assert_operator deadline + 300, :<=, limit * 60, "The loop must end before the job limit"
    {"merge_group" => true, "pull_request" => false, "workflow_dispatch" => false}.each do |event, expected|
      assert_equal expected, evaluate(watchdog.fetch("if"), {"github.event_name" => event}), event
    end
  end

  def test_the_watchdog_reads_the_jobs_of_its_run_and_cancels_that_run_only
    script = watchdog.fetch("steps").first.fetch("run")
    assert_includes script, %q(gh api "repos/$GH_REPO/actions/runs/$GITHUB_RUN_ID/jobs" --paginate)
    assert_includes script, %q(gh run cancel "$GITHUB_RUN_ID")
    assert_includes script, "while (( SECONDS < deadline )); do"
    assert_equal 1, script.scan("gh run cancel").length
    assert_equal 1, script.scan("gh api").length
    # The jobs that end the watch are the worker jobs of this workflow.
    names = WORKER_JOBS.map { |id| @workflow.fetch("jobs").fetch(id).fetch("name") }
    listed = script[/^workers=\((.*)\)$/, 1].scan(/"([^"]+)"/).flatten
    assert_equal names, listed
    assert_includes script, %(own="#{watchdog.fetch('name')}")
  end

  # The second watchdog stops a run whose merge-queue entry is gone (issue #717). It must not run code of the pull
  # request either: it has no checkout, and its decision script is read from the base commit of the merge group.
  def test_the_superseded_run_watchdog_reads_only_trusted_code_and_cancels_only_its_own_run
    job = @workflow.fetch("jobs").fetch(SUPERSEDED_WATCHDOG)
    assert_equal "Cancel a superseded queue run", job.fetch("name")
    {"merge_group" => true, "pull_request" => false, "workflow_dispatch" => false}.each do |event, expected|
      assert_equal expected, evaluate(job.fetch("if"), {"github.event_name" => event}), event
    end
    assert_equal "ubuntu-24.04", job.fetch("runs-on")
    limit = job.fetch("timeout-minutes")
    assert_equal 240, limit, "The superseded-run watchdog must keep its 240 minute job limit"
    # This watchdog ends by the LOOP_DEADLINE_SECONDS of the decision script, which the job fetches from the
    # merge base. The failure watchdog computes the same number inline, so the two copies must not drift.
    python = File.read(File.expand_path("cancel_superseded_queue_run.py", __dir__))
    script_deadline = python[/^LOOP_DEADLINE_SECONDS = (\d+)/, 1].to_i
    failure_deadline = @workflow.fetch("jobs").fetch(WATCHDOG).fetch("steps").first
                             .fetch("run")[/deadline=\$\(\(SECONDS \+ (\d+)\)\)/, 1].to_i
    assert_equal 14100, script_deadline, "The decision script must end its loop after 14100 seconds"
    assert_equal failure_deadline, script_deadline, "Both watchdogs must share one deadline number"
    assert_operator script_deadline + 300, :<=, limit * 60, "The loop must end before the job limit"
    steps = job.fetch("steps")
    assert_equal 1, steps.length
    step = steps.first
    assert_empty step.keys - %w[name env run]
    environment = {"GH_TOKEN" => "${{ github.token }}", "GH_REPO" => "${{ github.repository }}",
                   "SCRIPT_SHA" => "${{ github.event.merge_group.base_sha }}",
                   "HEAD_SHA" => "${{ github.event.merge_group.head_sha }}"}
    assert_equal environment, step.fetch("env")
    script = step.fetch("run")
    # No checkout and no action: the decision script is read from the base commit of the merge group, never from
    # the head of the pull request. For a later entry that base commit is the head of the entry ahead.
    assert_match(%r{repos/\$GH_REPO/contents/\.github/scripts/cancel_superseded_queue_run\.py\?ref=\$SCRIPT_SHA}, script)
    # The fetch of the decision script is bounded: a hung read must not hold the job for its whole limit.
    assert_match(/limit gh api "repos\/\$GH_REPO\/contents\//, script)
    assert_includes script, %q(timeout 60 "$@")
    assert_includes script, %q(--head-sha "$HEAD_SHA")
    assert_includes script, %q(--run-id "$GITHUB_RUN_ID")
    assert_equal 1, script.scan("python3").length
    # The jobs that make a run finishing are the worker jobs of this workflow.
    names = WORKER_JOBS.map { |id| @workflow.fetch("jobs").fetch(id).fetch("name") }
    listed = script.scan(/--worker "([^"]+)"/).flatten
    assert_equal names, listed
    # The job can never fail: the failure watchdog of the run cancels the run when any job of it fails.
    assert_match(/\|\| echo/, script)
    assert_includes script, "exit 0"
    # The decision script and its tests live in the repository and run in the hygiene job.
    assert File.exist?(File.expand_path("cancel_superseded_queue_run.py", __dir__))
    hygiene = @workflow.fetch("jobs").fetch("repository-hygiene").fetch("steps")
                       .find { |s| s["name"] == "Test GitHub automation" }
    assert_includes hygiene.fetch("run"), "python3 .github/scripts/test_cancel_superseded_queue_run.py"
  end

  # Runs the real step of the superseded-run watchdog with a fake `gh`. The fetch and the decode of the
  # decision script run for real. The first queue read lists `entry_oids`, every later read lists `later_oids`.
  # A `sitecustomize` advances a bounded monotonic clock instead of waiting 60 seconds.
  def run_superseded_watchdog(entry_oids:, worker_status:, later_oids: nil, contents_ok: true, cancel_exit: 0,
                              cancel_message: "")
    step = @workflow.fetch("jobs").fetch(SUPERSEDED_WATCHDOG).fetch("steps").first
    script = File.expand_path("cancel_superseded_queue_run.py", __dir__)
    Dir.mktmpdir do |dir|
      bin = File.join(dir, "bin")
      Dir.mkdir(bin)
      File.write(File.join(dir, "script.sh"), step.fetch("run"))
      [["queue.0.json", entry_oids], ["queue.1.json", later_oids || entry_oids]].each do |file, oids|
        nodes = oids.map { |oid| {"state" => "BUILDABLE", "headCommit" => {"oid" => oid}} }
        File.write(File.join(dir, file),
                   JSON.generate([{"data" => {"repository" => {"mergeQueue" => {"entries" => {
                     "nodes" => nodes, "pageInfo" => {"endCursor" => nil, "hasNextPage" => false}
                   }}}}}]))
      end
      File.write(File.join(dir, "sitecustomize.py"), <<~PY)
        import time
        clock = [0]
        time.monotonic = lambda: clock[0]
        def sleep(seconds):
            clock[0] += seconds
            if clock[0] > 180:
                raise RuntimeError("watchdog fixture did not finish")
        time.sleep = sleep
      PY
      rows = WORKER_JOBS.map do |id|
        {"name" => @workflow.fetch("jobs").fetch(id).fetch("name"), "status" => worker_status, "conclusion" => nil}
      end
      File.write(File.join(dir, "jobs.json"), JSON.generate([{"jobs" => rows}]))
      File.write(File.join(bin, "gh"), <<~SH)
        #!/usr/bin/env bash
        args="$*"
        if [[ "$1 $2" == "run cancel" ]]; then
          echo "$3" >> "#{dir}/cancelled"
          [[ -z "#{cancel_message}" ]] || echo "#{cancel_message}" >&2
          exit "#{cancel_exit}"
        fi
        if [[ "$args" == *"contents/.github/scripts/cancel_superseded_queue_run.py"* ]]; then
          [[ #{contents_ok} == true ]] || { echo "HTTP 404" >&2; exit 1; }
          base64 < "#{script}"
          exit 0
        fi
        if [[ "$args" == *graphql* ]]; then
          n=$(cat "#{dir}/queue-reads" 2>/dev/null || echo 0)
          echo $((n + 1)) > "#{dir}/queue-reads"
          cat "#{dir}/queue.$((n > 0 ? 1 : 0)).json"
          exit 0
        fi
        if [[ "$args" == */jobs* ]]; then
          cat "#{dir}/jobs.json"
          exit 0
        fi
        echo "2026-01-01T00:00:00Z"
      SH
      FileUtils.chmod(0o755, File.join(bin, "gh"))
      env = {"PATH" => "#{bin}:#{ENV.fetch('PATH')}", "GH_REPO" => "owner/repo", "GITHUB_RUN_ID" => "4242",
             "GH_TOKEN" => "unused", "RUNNER_TEMP" => dir.to_s, "SCRIPT_SHA" => "0" * 40, "HEAD_SHA" => "f" * 40,
             "PYTHONPATH" => dir.to_s}
      out, status = Timeout.timeout(30) { Open3.capture2e(env, "bash", File.join(dir, "script.sh")) }
      cancelled = File.exist?(File.join(dir, "cancelled")) ? File.read(File.join(dir, "cancelled")).split : []
      [status.exitstatus, cancelled, out]
    end
  end

  def test_the_superseded_watchdog_ends_green_and_cancels_only_the_own_run
    # The entry was in the queue and is gone, the run is old, and the workers run: one cancel of the own run,
    # then the job ends green.
    status, cancelled, out = run_superseded_watchdog(entry_oids: ["f" * 40], later_oids: ["e" * 40],
                                                    worker_status: "in_progress")
    assert_equal [0, ["4242"]], [status, cancelled]
    assert_equal ["Poll: KEEP.", "Poll: UNKNOWN.", "Poll: CANCEL."], out.lines.map(&:strip).grep(/^Poll:/)
    assert_includes out, "The run is cancelled."
    # Every worker is complete: the run merged or is finishing, so nothing is cancelled.
    status, cancelled, out = run_superseded_watchdog(entry_oids: ["e" * 40, "f" * 40], worker_status: "completed")
    assert_equal [0, []], [status, cancelled]
    assert_includes out, "Poll: KEEP; all worker jobs finished without a failure."
    # A cancel of an already ended run counts as a success.
    status, cancelled, = run_superseded_watchdog(entry_oids: ["f" * 40], later_oids: ["e" * 40],
                                                worker_status: "in_progress",
                                                cancel_exit: 1, cancel_message: "HTTP 409: already completed")
    assert_equal [0, ["4242"]], [status, cancelled]
    # A failed fetch of the decision script ends green and cancels nothing.
    status, cancelled, out = run_superseded_watchdog(entry_oids: ["e" * 40], worker_status: "in_progress",
                                                    contents_ok: false)
    assert_equal [0, []], [status, cancelled]
    assert_includes out, "is not readable"
  end

  # Runs the real script of the watchdog with a fake `gh` and no waiting. Each element of `responses` is the answer
  # of one jobs query: an Array of [name, status, conclusion] rows, or :error.
  def run_watchdog(responses, cancel_exit: 0, cancel_message: "")
    script = watchdog.fetch("steps").first.fetch("run")
    Dir.mktmpdir do |dir|
      bin = File.join(dir, "bin")
      Dir.mkdir(bin)
      File.write(File.join(dir, "script.sh"), script)
      responses.each_with_index do |response, index|
        jobs = response.is_a?(Symbol) ? [] : response.map do |name, status, conclusion|
          {"name" => name, "status" => status, "conclusion" => conclusion.empty? ? nil : conclusion}
        end
        File.write(File.join(dir, "response.#{index}"), JSON.generate({"jobs" => jobs}))
        File.write(File.join(dir, "error.#{index}"), response.is_a?(Symbol) ? {error: "1", denied: "2"}.fetch(response) : "0")
      end
      File.write(File.join(bin, "gh"), <<~SH)
        #!/usr/bin/env bash
        if [[ "$1 $2" == "run cancel" ]]; then
          echo "$3" >> "#{dir}/cancelled"
          [[ -z "${FAKE_CANCEL_MESSAGE:-}" ]] || echo "$FAKE_CANCEL_MESSAGE" >&2
          exit "${FAKE_CANCEL_EXIT:-0}"
        fi
        n=$(cat "#{dir}/calls" 2>/dev/null || echo 0)
        echo $((n + 1)) > "#{dir}/calls"
        i=$((n < #{responses.length} ? n : #{responses.length} - 1))
        if [[ "$(cat "#{dir}/error.$i")" == 1 ]]; then echo "HTTP 502" >&2; exit 1; fi
        if [[ "$(cat "#{dir}/error.$i")" == 2 ]]; then echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; fi
        # The real filter of the script runs on the JSON of the API.
        filter=""
        while [[ $# -gt 0 ]]; do if [[ "$1" == "--jq" ]]; then filter="$2"; fi; shift; done
        jq -r "$filter" "#{dir}/response.$i"
      SH
      # A script that never ends is stopped after 40 waits, so a broken loop fails the test instead of hanging it.
      File.write(File.join(bin, "sleep"), <<~SH)
        #!/usr/bin/env bash
        echo "$1" >> "#{dir}/slept"
        if [[ $(wc -l < "#{dir}/slept") -ge 40 ]]; then kill -9 "$PPID"; fi
      SH
      FileUtils.chmod(0o755, [File.join(bin, "gh"), File.join(bin, "sleep")])
      env = {"PATH" => "#{bin}:#{ENV.fetch('PATH')}", "GH_REPO" => "owner/repo", "GITHUB_RUN_ID" => "4242",
             "GH_TOKEN" => "unused", "FAKE_CANCEL_EXIT" => cancel_exit.to_s, "GITHUB_STEP_SUMMARY" => File.join(dir, "summary"),
             "FAKE_CANCEL_MESSAGE" => cancel_message}
      _out, status = Timeout.timeout(20) { Open3.capture2e(env, "bash", File.join(dir, "script.sh")) }
      cancelled = File.exist?(File.join(dir, "cancelled")) ? File.read(File.join(dir, "cancelled")).split : []
      calls = File.exist?(File.join(dir, "calls")) ? File.read(File.join(dir, "calls")).to_i : 0
      @waits = File.exist?(File.join(dir, "slept")) ? File.read(File.join(dir, "slept")).split : []
      @summary = File.exist?(File.join(dir, "summary")) ? File.read(File.join(dir, "summary")) : ""
      @output = _out
      [status.exitstatus, cancelled, calls]
    end
  end

  def workers(status:, conclusion: "success")
    WORKER_JOBS.map do |id|
      [@workflow.fetch("jobs").fetch(id).fetch("name"), status, status == "completed" ? conclusion : ""]
    end
  end

  def test_the_watchdog_cancels_on_the_first_failed_job_and_ends_when_the_workers_finish
    own = ["Cancel a queue run after a failure", "in_progress", ""]
    running = workers(status: "in_progress")
    failed_ui = workers(status: "in_progress").tap { |rows| rows[3] = [rows[3][0], "completed", "failure"] }
    # A failure: one cancel of this run, then the job ends.
    status, cancelled, calls = run_watchdog([running + [own], failed_ui + [own]])
    assert_equal [0, ["4242"], 2], [status, cancelled, calls]
    # A failed result job counts as well.
    result = ["Swift package tests", "completed", "failure"]
    assert_equal ["4242"], run_watchdog([running + [own, result]])[1]
    # All workers done without a failure: no cancel.
    status, cancelled, = run_watchdog([running + [own], workers(status: "completed") + [own]])
    assert_equal [0, []], [status, cancelled]
    # Cancelled or skipped jobs are not failures.
    cancelled_rows = workers(status: "completed").tap do |rows|
      rows[1..].each_index { |index| rows[index + 1] = [rows[index + 1][0], "completed", "cancelled"] }
    end + [own]
    assert_equal [0, []], run_watchdog([cancelled_rows]).first(2)
    # The own job never counts, also when it shows a failure.
    own_failed = ["Cancel a queue run after a failure", "completed", "failure"]
    assert_equal [0, []], run_watchdog([workers(status: "completed") + [own_failed]]).first(2)
    # A worker job that is not listed yet keeps the watch going until it appears.
    partial = workers(status: "completed").first(3) + [own]
    status, cancelled, calls = run_watchdog([partial, partial, workers(status: "completed") + [own]])
    assert_equal [0, [], 3], [status, cancelled, calls]
    assert_equal %w[30 30], @waits, "every wait is 30 seconds"
  end

  def test_the_watchdog_survives_api_errors_and_a_failing_cancel
    own = ["Cancel a queue run after a failure", "in_progress", ""]
    failed = workers(status: "completed", conclusion: "failure") + [own]
    status, cancelled, calls = run_watchdog([:error, :error, failed])
    assert_equal [0, ["4242"], 3], [status, cancelled, calls]
    assert_equal ["30", "30"], @waits.first(2), "every wait is 30 seconds"
    # A cancel request that fails ends the job red (the job is not required), also without a second attempt, unless
    # the run is already cancelled or completed.
    status, cancelled, = run_watchdog([failed], cancel_exit: 1, cancel_message: "HTTP 500")
    assert_equal [1, ["4242"]], [status, cancelled]
    status, cancelled, = run_watchdog([failed], cancel_exit: 1, cancel_message: "HTTP 409: Cannot cancel a workflow run that is completed")
    assert_equal [0, ["4242"]], [status, cancelled]
    # Server errors of GitHub that keep coming (20 reads in a row) end the watcher with a warning, not red: the run goes on
    # without a watcher, and the answer of GitHub is in the job summary.
    status, cancelled, calls = run_watchdog([:error])
    assert_equal [0, [], 20], [status, cancelled, calls]
    assert_includes @output, "::warning title=The queue run is not watched::"
    assert_includes @summary, "### The queue run is not watched"
    assert_includes @summary, "HTTP 502"
    # Any other answer that keeps coming (a missing scope, an unknown run) is a defect of the job and ends red.
    status, cancelled, calls = run_watchdog([:denied])
    assert_equal [1, [], 20], [status, cancelled, calls]
    assert_equal "", @summary
    # A read that works again before the 20th error resets the count: a failed job is still cancelled.
    status, cancelled, calls = run_watchdog([:error] * 19 + [failed])
    assert_equal [0, ["4242"], 20], [status, cancelled, calls]
    assert_equal "", @summary
    # A hygiene job that ended without success (a timeout is a cancelled job) cancels the run too; a manual cancel
    # of the whole run finds an already cancelled run and ends without an error.
    hygiene_timeout = workers(status: "in_progress").tap { |rows| rows[0] = [rows[0][0], "completed", "cancelled"] }
    assert_equal ["4242"], run_watchdog([hygiene_timeout + [own]])[1]
  end

  def test_every_result_job_runs_also_when_a_worker_job_is_cancelled
    results = @workflow.fetch("jobs").reject do |id, _|
      WORKER_JOBS.include?(id) || ALLOCATION_JOBS.include?(id) || PULL_REQUEST_ONLY_WORKERS.include?(id) || id == POLICY_JOB ||
        [WATCHDOG, SUPERSEDED_WATCHDOG].include?(id)
    end
    PULL_REQUEST_ONLY_WORKERS.each do |id|
      refute evaluate(@workflow.fetch("jobs").fetch(id).fetch("if"), {"github.event_name" => "merge_group"}), id
    end
    refute_empty results
    results.each do |id, job|
      assert_includes job.fetch("if").to_s, "always()", "#{id}: a cancelled run must still produce a failing check"
      refute_empty job.fetch("needs"), id
    end
  end

  def test_a_pull_request_is_checked_for_style_on_linux_and_every_other_event_on_the_macos_runner
    jobs = @workflow.fetch("jobs")
    linux = jobs.fetch("swift-style-linux")
    macos = jobs.fetch("package-verification")
    result = jobs.fetch("code-quality")
    assert_equal "ubuntu-24.04", linux.fetch("runs-on")
    assert_equal "Swift style", result.fetch("name")
    assert_includes REQUIRED_CHECKS, result.fetch("name")
    refute_includes REQUIRED_CHECKS, linux.fetch("name")
    {"pull_request" => [true, false], "merge_group" => [false, true], "workflow_dispatch" => [false, true]}
      .each do |event, (on_linux, on_macos)|
        context = {"github.event_name" => event}
        assert_equal on_linux, evaluate(linux.fetch("if"), context), "Linux job, #{event}"
        assert_equal on_macos, macos.fetch("if", "${{ true }}").then { |condition| evaluate(condition, context) }, "macOS job, #{event}"
      end
    assert_equal %w[package-replacement package-verification queue-path-policy swift-style-linux], result.fetch("needs").sort
    assert_equal "${{ always() }}", result.fetch("if")
    # The result job takes the verdict of the job that ran for the event, and nothing else.
    step = result.fetch("steps").find { |item| item["name"] == "Require Swift style" }
    assert_equal({"EVENT" => "${{ github.event_name }}", "LINUX_RESULT" => "${{ needs.swift-style-linux.outputs.style }}",
                  "WORKER_0" => "${{ needs.package-verification.result }}"}, step.fetch("env").reject { |key, _| key == "MACOS_RESULT" })
    verdicts = ["", "success", "failure", "skipped"]
    {"pull_request" => "LINUX_RESULT", "merge_group" => "MACOS_RESULT", "workflow_dispatch" => "MACOS_RESULT"}
      .each do |event, decisive|
        verdicts.product(verdicts).each do |linux_verdict, macos_verdict|
          env = {"EVENT" => event, "LINUX_RESULT" => linux_verdict, "MACOS_RESULT" => macos_verdict, "SKIP" => "false"}
          _out, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"))
          expected = env.fetch(decisive) == "success"
          assert_equal expected, status.success?, "#{event}: Linux #{linux_verdict.inspect}, macOS #{macos_verdict.inspect}"
        end
      end
    [linux, macos].each do |job|
      style = job.fetch("steps").find { |step| step["id"] == "style" }
      assert_equal "bash scripts/verify-swift-style.sh", style.fetch("run")
      assert_equal "${{ steps.style.outcome }}", job.fetch("outputs").fetch("style")
    end
    # The pinned tools: a hash for every download, and the SwiftLint version of the macOS action.
    install = linux.fetch("steps").find { |step| step["name"] == "Install the Swift toolchain and SwiftLint" }
    env = install.fetch("env")
    assert_match(/\A\h{64}\z/, env.fetch("SWIFT_SHA256"))
    assert_match(/\A\h{64}\z/, env.fetch("SWIFTLINT_SHA256"))
    script = install.fetch("run")
    # Each download is checked by a hash that fails the step, before anything is unpacked, over https only.
    checks = script.lines.select { |line| line.include?("sha256sum") }
    assert_equal 2, checks.length
    checks.each { |line| assert_match(/\A\s*echo "\$\{?\w+\}?  \$RUNNER_TEMP\/\S+" \| sha256sum --check\n?\z/, line) }
    assert script.index("sha256sum").to_i < script.index("tar -xzf")
    assert script.index("sha256sum", script.index("swiftlint.zip\" ")) < script.index("unzip")
    assert_match(/\Aset -euo pipefail/, script)
    assert_equal 2, script.scan("--proto '=https' --proto-redir '=https'").length
    assert_equal 2, script.scan("--max-time").length
    assert_equal 2, script.scan("--retry 3").length
    refute_match(/latest/i, script)
    action = YAML.load_file(File.join(WORKFLOWS, "../actions/install-swiftlint/action.yml"), aliases: true)
    assert_equal action.fetch("runs").fetch("steps").first.fetch("env").fetch("SWIFTLINT_VERSION"), env.fetch("SWIFTLINT_VERSION")
    style = linux.fetch("steps").find { |step| step["id"] == "style" }
    assert_equal "${{ runner.temp }}/swift/usr/lib", style.fetch("env").fetch("LINUX_SOURCEKIT_LIB_PATH")
    refute_nil style.fetch("env").fetch("SWIFT_FORMAT_EXECUTABLE")
    refute_nil style.fetch("env").fetch("SWIFTLINT_EXECUTABLE")
  end

  def test_every_diff_step_uses_event_commits
    refute_empty diff_steps
    contexts = [
      [{"github.event.pull_request.base.sha" => "pr-base", "github.event.pull_request.head.sha" => "pr-head", "github.sha" => "merge"}, "pr-base", "pr-head"],
      [{"github.event.merge_group.base_sha" => "queue-base", "github.event.merge_group.head_sha" => "queue-head", "github.sha" => "merge"}, "queue-base", "queue-head"],
      [{"github.sha" => "dispatch-head"}, nil, "dispatch-head"]
    ]
    diff_steps.reject { |step| step["name"] == "Select macOS jobs" }.each do |step|
      contexts.each do |context, base, head|
        actual_base = evaluate(step["env"]["BASE_SHA"], context)
        base.nil? ? assert_nil(actual_base, step["name"]) : assert_equal(base, actual_base, step["name"])
        assert_equal head, evaluate(step["env"]["HEAD_SHA"], context), step["name"]
      end
    end
  end

  def concurrency(context)
    @workflow.fetch("concurrency").fetch("group").gsub(/\$\{\{.*?\}\}/) { |expression| evaluate(expression, context).to_s }
  end

  def test_queue_groups_do_not_cancel_each_other_or_pull_requests
    queue = {"github.event_name" => "merge_group", "github.event.merge_group.head_sha" => "queue-one"}
    other_queue = queue.merge("github.event.merge_group.head_sha" => "queue-two")
    pr = {"github.event_name" => "pull_request", "github.event.pull_request.number" => 42}
    refute_equal concurrency(queue), concurrency(other_queue)
    refute_equal concurrency(queue), concurrency(pr)
    refute evaluate(@workflow["concurrency"]["cancel-in-progress"], queue)
    assert evaluate(@workflow["concurrency"]["cancel-in-progress"], pr)
    assert_equal concurrency(pr), concurrency(pr.merge("github.sha" => "new-head"))
  end

  def test_other_workflows_stay_outside_the_queue
    Dir[File.join(WORKFLOWS, "*.yml")].each do |path|
      next if File.basename(path) == "pull-request.yml"
      refute (YAML.load_file(path, aliases: true)["on"] || YAML.load_file(path, aliases: true).fetch(true)).key?("merge_group"), File.basename(path)
    end
  end

  # The iPhone Duo UI tests give advice on request: the label ui-duo on a pull request that changes UI code, or a manual
  # dispatch. They never block a merge. The nightly run covers main on the iPhone Duo every day.
  def test_the_duo_ui_tests_run_on_request_for_ui_pull_requests_and_never_block
    workflow = YAML.load_file(File.join(WORKFLOWS, "duo-ui-tests.yml"), aliases: true)
    events = workflow["on"] || workflow.fetch(true)
    assert_equal %w[pull_request workflow_dispatch], events.keys
    assert_equal %w[opened reopened synchronize labeled], events.fetch("pull_request").fetch("types")
    paths = events.fetch("pull_request").fetch("paths")
    project = YAML.load_file(File.join(WORKFLOWS, "../../project.yml"), aliases: true)
    sources = project.fetch("targets").fetch("EncryptedMemoriesMobileUITests").fetch("sources")
    assert_includes sources, "iOSUITests"
    sources.each do |source|
      path = source.is_a?(Hash) ? source.fetch("path") : source
      assert_includes paths, File.directory?(File.join(WORKFLOWS, "../..", path)) ? "#{path}/**" : path
    end
    %w[iOSApp/** iOSWidget/** project.yml scripts/verify-ios-app-tests.sh scripts/build-paths.sh
       .github/scripts/run_ui_tests_with_retry.sh .github/scripts/nightly_ui_evidence.py
       .github/scripts/ios_simulator.py .github/scripts/stop_after_failed_cases.py .github/scripts/run_with_timeout_retry.py
       .github/workflows/duo-ui-tests.yml].each do |path|
      assert_includes paths, path
    end
    assert_equal ["duo-ui"], workflow.fetch("jobs").keys
    job = workflow.fetch("jobs").fetch("duo-ui")
    assert_equal true, job.fetch("continue-on-error")
    # Without the label ui-duo the job skips. Another label on the pull request skips it too, in a group of its own, so
    # that the run never cancels a Duo run in progress.
    condition = job.fetch("if")
    assert_includes condition, "github.event_name == 'workflow_dispatch'"
    assert_includes condition, "contains(github.event.pull_request.labels.*.name, 'ui-duo')"
    assert_includes condition, "github.event.action != 'labeled' || github.event.label.name == 'ui-duo'"
    group = workflow.fetch("concurrency").fetch("group")
    assert_includes group, "github.event.action == 'labeled' && github.event.label.name != 'ui-duo'"
    assert_includes group, "github.run_id"
    assert_equal true, workflow.fetch("concurrency").fetch("cancel-in-progress")
    # The suite needs 98 to 153 minutes on the hosted runner (nightly measurement); the limit leaves room for that.
    assert_equal 210, job.fetch("timeout-minutes")
    refute_includes REQUIRED_CHECKS, job.fetch("name")
    assert_equal({"contents" => "read"}, workflow.fetch("permissions"))
    assert_equal @workflow.fetch("env").fetch("DEVELOPER_DIR"), workflow.fetch("env").fetch("DEVELOPER_DIR")
  end

  # The nightly run is the only hosted UI coverage of main, because the merge queue never runs the UI tests
  # (#1134, #1197), and it backs the release gate (#1166); it never touches pull requests or the queue.
  def test_nightly_ui_tests_cover_main_on_both_simulators_and_never_block
    workflow = YAML.load_file(File.join(WORKFLOWS, "nightly-ui-tests.yml"), aliases: true)
    events = workflow["on"] || workflow.fetch(true)
    assert_equal %w[schedule workflow_dispatch], events.keys
    assert_equal [{"cron" => "30 2 * * *"}], events.fetch("schedule")
    jobs = workflow.fetch("jobs")
    assert_equal %w[select default-simulator-self-hosted default-simulator-watch default-simulator-hosted default-simulator iphone-duo], jobs.keys
    jobs.each_value do |job|
      refute job.key?("continue-on-error"), "a failed nightly UI test must fail the job"
      refute_includes REQUIRED_CHECKS, job.fetch("name")
    end
    assert_equal SELF_HOSTED_RUNNER, jobs.fetch("default-simulator-self-hosted").fetch("runs-on")
    assert_equal "xcode-27", jobs.fetch("default-simulator-hosted").fetch("runs-on")
    assert_equal "xcode-27", jobs.fetch("iphone-duo").fetch("runs-on")
    %w[select default-simulator-watch default-simulator].each { |id| assert_equal "ubuntu-24.04", jobs.fetch(id).fetch("runs-on") }
    assert_equal 240, jobs.fetch("default-simulator-self-hosted").fetch("timeout-minutes")
    assert_equal 240, jobs.fetch("default-simulator-hosted").fetch("timeout-minutes")
    assert_equal 210, jobs.fetch("iphone-duo").fetch("timeout-minutes")
    assert_equal({"contents" => "read", "actions" => "read"}, workflow.fetch("permissions"))
    assert_equal @workflow.fetch("env").fetch("DEVELOPER_DIR"), workflow.fetch("env").fetch("DEVELOPER_DIR")
  end

  # A nightly job is green only when UI tests ran (#1134, read by the release gate #1166): the evidence step is the
  # last judge of each job, whatever happened to the steps before it, and the pull-request Duo job stays as it is.
  CLAIMED = "steps.claim.outputs.proceed != 'false'"
  NIGHTLY_EVIDENCE = {
    "default-simulator-self-hosted" => {"key" => "default-simulator", "result" => "ios-ui.xcresult",
                                        "artifact" => "nightly-ui-evidence-default-simulator", "if" => "${{ always() && #{CLAIMED} }}"},
    "default-simulator-hosted" => {"key" => "default-simulator", "result" => "ios-ui.xcresult",
                                   "artifact" => "nightly-ui-evidence-default-simulator", "if" => "${{ always() && #{CLAIMED} }}"},
    "iphone-duo" => {"key" => "iphone-duo", "result" => "ios-ui-duo.xcresult", "artifact" => "nightly-ui-evidence-iphone-duo", "if" => "${{ always() }}"}
  }.freeze

  def nightly_job(id)
    YAML.load_file(File.join(WORKFLOWS, "nightly-ui-tests.yml"), aliases: true).fetch("jobs").fetch(id)
  end

  def nightly_step(job_id, step_id)
    nightly_job(job_id).fetch("steps").find { |step| step["id"] == step_id }
  end

  def test_nightly_jobs_end_with_an_evidence_step_that_decides_the_result_and_an_artifact_upload
    NIGHTLY_EVIDENCE.each do |job_id, expected|
      steps = nightly_job(job_id).fetch("steps")
      evidence = nightly_step(job_id, "evidence")
      refute_nil evidence, "#{job_id} needs the evidence step"
      assert_equal expected.fetch("if"), evidence.fetch("if"), "the evidence step runs after every failure, also after a time limit, and never depends on an earlier outcome"
      refute evidence.key?("continue-on-error"), "a failed evidence step must fail the job"
      assert_equal expected.fetch("key"), evidence.fetch("env").fetch("JOB_ID")
      assert_equal "${{ runner.temp }}/#{expected.fetch("result")}", evidence.fetch("env").fetch("RESULT")
      assert_includes evidence.fetch("run"), "nightly_ui_evidence.py"
      assert_operator steps.index(nightly_step(job_id, "ui")), :<, steps.index(evidence)
      upload = steps.find { |step| step["uses"].to_s.start_with?("actions/upload-artifact") && step.dig("with", "name") == expected.fetch("artifact") }
      refute_nil upload, "#{job_id} uploads the evidence under a fixed name"
      assert_equal expected.fetch("if"), upload.fetch("if")
      assert_equal "${{ runner.temp }}/ui-evidence/ui-evidence.json", upload.fetch("with").fetch("path")
      assert_equal "error", upload.fetch("with").fetch("if-no-files-found")
      # A rerun keeps the run id, so the static name exists from the earlier attempt: without `overwrite` the upload
      # of the new attempt fails with a name conflict; with it the old artifact is deleted and the new one replaces it.
      assert_equal true, upload.fetch("with")["overwrite"]
      assert_operator steps.index(evidence), :<, steps.index(upload)
    end
  end

  # A hang ends the step, not the job: the Duo job bounds each long step, so that the evidence is still written and
  # uploaded inside the limit of the job. The three limits are the bound of a hang; they may add up to more than the job.
  def test_the_nightly_duo_job_bounds_its_long_steps_and_the_ui_step_outlasts_the_longest_measured_run
    steps = nightly_job("iphone-duo").fetch("steps")
    limits = {"prepare" => 20, "test-build" => 40, "ui" => 165}
    limits.each { |id, minutes| assert_equal minutes, steps.find { |step| step["id"] == id }.fetch("timeout-minutes"), id }
    assert_operator limits.fetch("ui"), :>, 153, "the longest measured nightly Duo run took 153 minutes"
    assert_operator limits.fetch("prepare") + limits.fetch("test-build") + limits.fetch("ui"), :>, 210
    ui_index = steps.index(steps.find { |step| step["id"] == "ui" })
    steps[(ui_index + 1)..].each { |step| refute step.key?("timeout-minutes") && step["timeout-minutes"] > 5, "a step after the tests stays short: #{step["name"]}" }
  end

  # The nightly run is run once more when every failed job names the infrastructure (a lost runner, a time limit). The release gate reads only the latest attempt, so the whole run starts again.
  def test_a_nightly_run_that_failed_for_the_infrastructure_is_run_once_more_by_a_workflow_with_a_separate_write_job
    workflow = YAML.load_file(File.join(WORKFLOWS, "nightly-retry.yml"), aliases: true)
    trigger = workflow["on"] || workflow.fetch(true)
    assert_equal ["Nightly iOS UI tests"], trigger.dig("workflow_run", "workflows")
    assert_equal YAML.load_file(File.join(WORKFLOWS, "nightly-ui-tests.yml"), aliases: true).fetch("name"), "Nightly iOS UI tests"
    assert_equal ["completed"], trigger.dig("workflow_run", "types")
    assert_equal({}, workflow.fetch("permissions"))
    assert_equal %w[classify rerun], workflow.fetch("jobs").keys
    classify = workflow.dig("jobs", "classify")
    rerun = workflow.dig("jobs", "rerun")
    assert_equal({"contents" => "read", "actions" => "read", "checks" => "read"}, classify.fetch("permissions"))
    assert_equal({"actions" => "write"}, rerun.fetch("permissions"), "the write scope and nothing else")
    condition = classify.fetch("if")
    assert_includes condition, "github.event.workflow_run.conclusion == 'failure' || github.event.workflow_run.conclusion == 'cancelled'"
    assert_includes condition, "github.event.workflow_run.run_attempt == 1"
    assert_includes condition, "github.event.workflow_run.head_repository.full_name == github.repository"
    assert_includes condition, "github.event.workflow_run.path == '.github/workflows/nightly-ui-tests.yml'"
    assert_equal "classify", rerun.fetch("needs")
    assert_equal "needs.classify.outputs.retry == 'true'", rerun.fetch("if")
    assert_equal 1, rerun.fetch("steps").length
    rerun.fetch("steps").each { |step| refute step.key?("uses"), "the job with the write scope uses no action and checks out nothing" }
    checkout = classify.fetch("steps").find { |step| step["uses"].to_s.start_with?("actions/checkout") }
    assert_equal({"persist-credentials" => false}, checkout.fetch("with"))
    assert_includes classify.fetch("steps").map { |step| step["run"].to_s }.join, "ci_failure_kind.py --classify-jobs"
    assert_includes hygiene_step("Test GitHub automation").fetch("run"), "python3 .github/scripts/test_ci_failure_kind.py"
    command = rerun.fetch("steps").first.fetch("run")
    assert_includes command, 'gh run rerun "$RUN_ID" --repo "$GITHUB_REPOSITORY"'
    refute_includes command, "--failed", "the release gate refuses a job that stays in an older attempt"
    # A maintainer can restart the run between classification and the write job.
    stub = <<~'BASH'
      gh() {
        case "$1" in
          api) printf '%s\n' "$STATE" ;;
          run) printf '%s\n' "$*" ;;
          *) exit 92 ;;
        esac
      }
    BASH
    ["1\tcompleted\tfailure", "1\tcompleted\tcancelled", "2\tcompleted\tfailure", "1\tin_progress\tfailure",
     "1\tcompleted\tsuccess", "1", ""].each do |state|
      env = {"STATE" => state, "GITHUB_REPOSITORY" => "example/repository", "RUN_ID" => "4242", "GITHUB_STEP_SUMMARY" => File::NULL}
      output, error, status = Open3.capture3(env, "bash", "-c", stub + command)
      assert status.success?, error
      allowed = ["1\tcompleted\tfailure", "1\tcompleted\tcancelled"].include?(state)
      assert_equal allowed ? "run rerun 4242 --repo example/repository\n" : "", output, state.inspect
    end
    scripts = workflow.fetch("jobs").values.flat_map { |job| job.fetch("steps").map { |step| step["run"].to_s } }.join
    refute_includes scripts, "github.event.workflow_run.head_branch", "no field of the triggering run enters a script"
    refute_includes scripts, "${{", "no expression enters a script; the data comes through env"
  end

  # The summary of a failed run lives in its own run, reads only, starts nothing and runs no code of the summarized run.
  def test_a_failed_run_gets_its_summary_from_a_workflow_with_read_scopes_only
    workflow = YAML.load_file(File.join(WORKFLOWS, "failure-summary.yml"), aliases: true)
    trigger = workflow["on"] || workflow.fetch(true)
    files = %w[pull-request.yml nightly-ui-tests.yml duo-ui-tests.yml testflight-internal.yml]
    assert_equal files.map { |file| YAML.load_file(File.join(WORKFLOWS, file), aliases: true).fetch("name") }, trigger.dig("workflow_run", "workflows")
    assert_equal ["completed"], trigger.dig("workflow_run", "types")
    assert_equal({}, workflow.fetch("permissions"))
    assert_equal %w[summarize], workflow.fetch("jobs").keys
    job = workflow.dig("jobs", "summarize")
    assert_equal({"contents" => "read", "actions" => "read", "checks" => "read"}, job.fetch("permissions"), "read scopes only")
    condition = job.fetch("if")
    %w[failure timed_out cancelled].each { |conclusion| assert_includes condition, "github.event.workflow_run.conclusion == '#{conclusion}'" }
    assert_includes condition, "github.event.workflow_run.head_repository.full_name == github.repository"
    files.each { |file| assert_includes condition, ".github/workflows/#{file}" }
    checkout = job.fetch("steps").find { |step| step["uses"].to_s.start_with?("actions/checkout") }
    assert_equal({"persist-credentials" => false}, checkout.fetch("with"))
    scripts = job.fetch("steps").map { |step| step["run"].to_s }.join
    assert_includes scripts, "ci_health_summary.py"
    refute_includes scripts, "${{", "no expression enters a script; the data comes through env"
    refute_match(/gh (run|workflow) |--method|-X /, scripts, "the summary starts nothing and changes nothing")
    assert_includes hygiene_step("Test GitHub automation").fetch("run"), "python3 .github/scripts/test_ci_health_summary.py"
  end

  # The only steps of the nightly run that may continue after a failure: diagnostics, the simulator preboot and the
  # optional retention of result bundles. Every other step decides the result, so a failure of it fails the job.
  DEFAULT_SIMULATOR_CONTINUE_ON_ERROR = [
    "Record the runner state at the start", "Start the simulator",
    "Retain the result of the first attempt after a retry", "Record the runner state at the end"
  ].freeze
  NIGHTLY_CONTINUE_ON_ERROR = {
    "default-simulator-self-hosted" => DEFAULT_SIMULATOR_CONTINUE_ON_ERROR,
    "default-simulator-hosted" => DEFAULT_SIMULATOR_CONTINUE_ON_ERROR,
    "iphone-duo" => [
      "Record the runner state at the start", "Start the simulator", "Report the retried tests and the free disk",
      "Retain the UI test result", "Record the runner state at the end"
    ]
  }.freeze

  def test_the_nightly_run_continues_on_error_only_in_diagnostics_preboot_and_result_retention
    workflow = YAML.load_file(File.join(WORKFLOWS, "nightly-ui-tests.yml"), aliases: true)
    assert_equal NIGHTLY_CONTINUE_ON_ERROR.keys.sort, workflow.fetch("jobs").slice(*NIGHTLY_CONTINUE_ON_ERROR.keys).keys.sort
    workflow.fetch("jobs").slice(*NIGHTLY_CONTINUE_ON_ERROR.keys).each do |job_id, job|
      refute job.key?("continue-on-error"), "#{job_id}: no job may continue on error"
      continuing = job.fetch("steps").select { |step| step.key?("continue-on-error") }
      continuing.each do |step|
        assert_equal true, step.fetch("continue-on-error"), "#{job_id}: continue-on-error must be the literal true, never an expression"
      end
      assert_equal NIGHTLY_CONTINUE_ON_ERROR.fetch(job_id).sort, continuing.map { |step| step.fetch("name") }.sort
      # The steps that decide the result never continue: checkout, Duo simulator, prepare, build, UI tests, evidence and its upload.
      %w[duo prepare test-build ui evidence].each do |id|
        step = job.fetch("steps").find { |candidate| candidate["id"] == id }
        next if step.nil?
        refute step.key?("continue-on-error"), "#{job_id}: step #{id} decides the result"
      end
      deciding = job.fetch("steps").select { |step| step["name"] == "Retain the UI test evidence" || step["name"] == "Check out source" }
      assert_equal 2, deciding.size
      deciding.each { |step| refute step.key?("continue-on-error"), "#{job_id}: #{step["name"]} decides the result" }
    end
  end

  def run_nightly_evidence_step(job_id, summary:, result_bundle: true, sha: nil)
    root = File.expand_path("../..", WORKFLOWS)
    head, = Open3.capture2("git", "rev-parse", "HEAD", chdir: root)
    step = nightly_step(job_id, "evidence")
    refute_nil step, "#{job_id} needs the evidence step"
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "summary.json"), summary)
      File.write(File.join(dir, "xcrun"), "#!/usr/bin/env bash\n[[ \"$1 $2 $3 $4\" == 'xcresulttool get test-results summary' ]] || exit 1\ncat \"$STUB_SUMMARY\"\n")
      FileUtils.chmod(0o755, File.join(dir, "xcrun"))
      FileUtils.mkdir_p(File.join(dir, "result.xcresult")) if result_bundle
      env = {
        "PATH" => "#{dir}:#{ENV.fetch("PATH")}", "STUB_SUMMARY" => File.join(dir, "summary.json"),
        "JOB_ID" => NIGHTLY_EVIDENCE.fetch(job_id).fetch("key"), "RESULT" => File.join(dir, "result.xcresult"), "EVIDENCE_DIR" => File.join(dir, "ui-evidence"),
        "GITHUB_SHA" => sha || head.strip, "GITHUB_RUN_ID" => "43090077070", "GITHUB_RUN_ATTEMPT" => "2"
      }
      out, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: root)
      file = File.join(dir, "ui-evidence", "ui-evidence.json")
      [out, status, File.exist?(file) ? JSON.parse(File.read(file)) : nil, head.strip]
    end
  end

  def summary_json(passed:, skipped: 0, failed: 0, expected: 0)
    JSON.generate(
      "result" => (failed.positive? ? "Failed" : passed.positive? ? "Passed" : "Skipped"),
      "totalTestCount" => passed + skipped + failed + expected, "passedTests" => passed, "failedTests" => failed,
      "skippedTests" => skipped, "expectedFailures" => expected,
      "devicesAndConfigurations" => [{"device" => {"deviceName" => "Simulator", "osVersion" => "27.1"}}]
    )
  end

  def test_the_evidence_step_of_each_nightly_job_writes_the_evidence_only_for_a_real_passing_run
    NIGHTLY_EVIDENCE.each_key do |job_id|
      out, status, evidence, head = run_nightly_evidence_step(job_id, summary: summary_json(passed: 12, skipped: 2, expected: 1))
      assert status.success?, out
      assert_equal({"schema" => 1, "job" => NIGHTLY_EVIDENCE.fetch(job_id).fetch("key"), "run_id" => 43090077070, "run_attempt" => 2, "commit" => head,
                    "simulator" => {"name" => "Simulator", "os" => "27.1"},
                    "executed" => 15, "passed" => 12, "failed" => 0, "skipped" => 2, "expected_failures" => 1, "ok" => true}, evidence)
      # The red cases: all skipped, only expected failures, a failed test, no result bundle, and a checkout that is not the run commit.
      [
        {summary: summary_json(passed: 0, skipped: 12)},
        {summary: summary_json(passed: 0, expected: 3)},
        {summary: summary_json(passed: 11, failed: 1)},
        {summary: summary_json(passed: 12), result_bundle: false},
        {summary: summary_json(passed: 12), sha: "f" * 40}
      ].each do |arguments|
        out, status, = run_nightly_evidence_step(job_id, **arguments)
        refute status.success?, "#{job_id} #{arguments.keys}: #{out}"
        assert_includes out, "::error::"
      end
    end
  end

  def run_duo_simulator_step(types:, runtimes:, workflow: "nightly-ui-tests.yml", job: "iphone-duo")
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "types.json"), JSON.generate("devicetypes" => types))
      File.write(File.join(dir, "runtimes.json"), JSON.generate("runtimes" => runtimes))
      File.write(File.join(dir, "xcrun"), <<~STUB)
        #!/usr/bin/env bash
        case "$*" in
          "simctl list devicetypes -j") cat "$STUB_DIR/types.json" ;;
          "simctl list runtimes -j") cat "$STUB_DIR/runtimes.json" ;;
          simctl\\ create*) echo "11111111-2222-3333-4444-555555555555" ;;
          *) exit 1 ;;
        esac
      STUB
      FileUtils.chmod(0o755, File.join(dir, "xcrun"))
      env = {"PATH" => "#{dir}:#{ENV.fetch("PATH")}", "STUB_DIR" => dir,
             "GITHUB_OUTPUT" => File.join(dir, "output"), "GITHUB_STEP_SUMMARY" => File.join(dir, "summary")}
      root = File.expand_path("../..", WORKFLOWS)
      step = YAML.load_file(File.join(WORKFLOWS, workflow), aliases: true).fetch("jobs").fetch(job).fetch("steps").find { |candidate| candidate["id"] == "duo" }
      out, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: root)
      output = File.exist?(env["GITHUB_OUTPUT"]) ? File.read(env["GITHUB_OUTPUT"]) : ""
      [out, status, output]
    end
  end

  def test_the_nightly_duo_job_fails_when_no_duo_simulator_can_be_created
    duo_type = {"name" => "iPhone Duo", "identifier" => "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"}
    runtime = lambda do |version|
      {"isAvailable" => true, "platform" => "iOS", "version" => version, "buildversion" => "24B1",
       "identifier" => "com.apple.CoreSimulator.SimRuntime.iOS-#{version.tr(".", "-")}", "supportedDeviceTypes" => [{"name" => "iPhone Duo"}]}
    end
    out, status, output = run_duo_simulator_step(types: [duo_type], runtimes: [runtime.call("27.1")])
    assert status.success?, out
    assert_includes output, "found=true"
    assert_includes output, "udid=11111111-2222-3333-4444-555555555555"
    # No Duo device type, no runtime, and a runtime of another major version all fail closed with a message.
    [[[], [runtime.call("27.1")]], [[duo_type], []], [[duo_type], [runtime.call("26.4")]]].each do |types, runtimes|
      out, status, output = run_duo_simulator_step(types: types, runtimes: runtimes)
      refute status.success?, "a missing Duo simulator must not end green: #{out}"
      assert_includes out, "::error::"
      refute_includes output, "found=true"
    end
  end

  # The pull-request Duo job gives advice: a runner without the Duo runtime skips the tests and nothing fails.
  def test_the_pull_request_duo_job_skips_without_a_duo_simulator_and_runs_with_one
    duo_type = {"name" => "iPhone Duo", "identifier" => "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"}
    runtime = {"isAvailable" => true, "platform" => "iOS", "version" => "27.1", "buildversion" => "24B1",
               "identifier" => "com.apple.CoreSimulator.SimRuntime.iOS-27-1", "supportedDeviceTypes" => [{"name" => "iPhone Duo"}]}
    out, status, output = run_duo_simulator_step(types: [duo_type], runtimes: [runtime], workflow: "duo-ui-tests.yml", job: "duo-ui")
    assert status.success?, out
    assert_includes output, "found=true"
    assert_includes output, "udid=11111111-2222-3333-4444-555555555555"
    out, status, output = run_duo_simulator_step(types: [duo_type], runtimes: [], workflow: "duo-ui-tests.yml", job: "duo-ui")
    assert status.success?, "a missing Duo runtime gives advice only: #{out}"
    refute_includes out, "::error::"
    assert_includes output, "found=false"
    refute_includes output, "found=true"
  end

  # One script chooses the Duo runtime for the pull-request Duo job and for the nightly run (create_duo_simulator.py,
  # with its own tests); neither workflow carries a copy of the lookup.
  def test_both_duo_workflows_create_the_simulator_with_the_shared_script
    [["nightly-ui-tests.yml", "iphone-duo"], ["duo-ui-tests.yml", "duo-ui"]].each do |file, job_id|
      job = YAML.load_file(File.join(WORKFLOWS, file), aliases: true).fetch("jobs").fetch(job_id)
      step = job.fetch("steps").find { |candidate| candidate["id"] == "duo" }
      assert_includes step.fetch("run"), "create_duo_simulator.py", file
      refute_includes step.fetch("run"), "simctl", "#{file} must not carry its own simctl lookup"
      steps = job.fetch("steps")
      boot = steps.find { |s| s.dig("env", "IOS_TEST_ACTION") == "boot-simulator" }
      refute_nil boot, file
      prepare, build, ui = %w[prepare test-build ui].map { |id| steps.find { |s| s["id"] == id } }
      assert_operator steps.index(prepare), :<, steps.index(boot), file
      assert_operator steps.index(boot), :<, steps.index(build), file
      assert_equal build.fetch("if"), boot.fetch("if"), file
      assert_equal true, boot.fetch("continue-on-error"), file
      assert_equal 2, boot.fetch("timeout-minutes"), file
      assert_equal "bash ./scripts/verify-ios-app-tests.sh", boot.fetch("run"), file
      [boot, build, ui].each do |s|
        assert_equal 'platform=iOS Simulator,id=${{ steps.duo.outputs.udid }}', s.dig("env", "IOS_TEST_DESTINATION"), file
      end
    end
    duo = YAML.load_file(File.join(WORKFLOWS, "duo-ui-tests.yml"), aliases: true)
    assert_includes (duo["on"] || duo.fetch(true)).fetch("pull_request").fetch("paths"), ".github/scripts/create_duo_simulator.py"
  end

  # The repository is public: a job on the self-hosted runner runs only for events that a person with write access starts
  # (#1773). Pull requests from forks, issues, pushes and workflow_run never reach it.
  TRUSTED_EVENTS = %w[merge_group schedule workflow_dispatch release].freeze

  def test_only_trusted_events_reach_the_self_hosted_runner
    reached = []
    Dir[File.join(WORKFLOWS, "*.yml")].sort.each do |path|
      workflow = YAML.load_file(path, aliases: true)
      events = workflow["on"] || workflow.fetch(true)
      events = events.is_a?(Hash) ? events.keys : Array(events)
      workflow.fetch("jobs").each do |id, job|
        next unless Array(job["runs-on"]).any? { |label| label.to_s.casecmp?("self-hosted") || label.to_s.casecmp?("em-selfhosted-xl") }
        reached << "#{File.basename(path)}:#{id}"
        assert_empty events - TRUSTED_EVENTS, "#{File.basename(path)}:#{id} runs on the self-hosted runner for #{events - TRUSTED_EVENTS}"
        assert_equal SELF_HOSTED_RUNNER, job.fetch("runs-on"), "#{id} names every label of the runner"
      end
    end
    assert_includes reached, "nightly-ui-tests.yml:default-simulator-self-hosted"
  end

  # Both twins run the same steps. A self-hosted twin works only after its claim; a hosted twin has no claim.
  def test_both_twins_run_one_step_list_that_follows_the_claim
    jobs = YAML.load_file(File.join(WORKFLOWS, "nightly-ui-tests.yml"), aliases: true).fetch("jobs")
    steps = jobs.fetch("default-simulator-self-hosted").fetch("steps")
    assert_equal steps, jobs.fetch("default-simulator-hosted").fetch("steps")
    assert_equal "Check out source", steps[0].fetch("name")
    claim = steps[1]
    assert_equal "claim", claim.fetch("id")
    assert_equal "${{ runner.environment == 'self-hosted' }}", claim.fetch("if")
    assert_includes claim.fetch("run"), %(claim --watch-job "#{jobs.fetch("default-simulator-watch").fetch("name")}")
    assert_includes jobs.fetch("default-simulator-watch").fetch("steps").map { |step| step["run"] }.join,
                    %(watch --job "#{jobs.fetch("default-simulator-self-hosted").fetch("name")}")
    steps.drop(2).each do |step|
      assert_match(/steps\.claim\.outputs\.proceed (!= 'false'|== 'true')/, step.fetch("if"), "#{step["name"] || step["uses"]} must follow the claim")
    end
  end

  # One decision routes the job: the hosted twin runs unless the self-hosted twin got it, and the job with the name that
  # the release gate reads is green only when that twin is green.
  def test_exactly_one_twin_runs_the_default_simulator_job_and_the_gate_job_requires_it
    jobs = YAML.load_file(File.join(WORKFLOWS, "nightly-ui-tests.yml"), aliases: true).fetch("jobs")
    gate = jobs.fetch("default-simulator")
    assert_equal "Nightly iOS UI tests (default simulator)", gate.fetch("name")
    # A re-run names the UI tests that failed on the self-hosted runner before (the annotations need checks: read).
    assert_equal({"actions" => "read", "checks" => "read", "contents" => "read"}, gate.fetch("permissions"))
    name_step = gate.fetch("steps").find { |step| step["name"] == "Name the runner of the job" }
    assert_includes name_step.fetch("run"), %(--self-hosted-job "#{jobs.fetch("default-simulator-self-hosted").fetch("name")}")
    require_step = gate.fetch("steps").find { |step| step["name"] == "Require the twin that got the job" }
    [
      ["hosted", nil, "hosted"], ["self-hosted", "self-hosted", "self-hosted"],
      ["self-hosted", "hosted", "hosted"], ["self-hosted", nil, "hosted"], [nil, nil, "hosted"]
    ].each do |select, watch, twin|
      context = {"needs.select.outputs.default-simulator" => select, "needs.default-simulator-watch.outputs.decision" => watch}
      assert_equal twin == "self-hosted", evaluate(jobs.fetch("default-simulator-self-hosted").fetch("if"), context) && watch == "self-hosted",
                   "self-hosted twin for #{select.inspect}/#{watch.inspect}"
      assert_equal twin == "hosted", evaluate(jobs.fetch("default-simulator-hosted").fetch("if"), context), "hosted twin for #{select.inspect}/#{watch.inspect}"
      decision = evaluate(gate.fetch("env").fetch("DECISION"), context)
      assert_equal twin, decision
      %w[success failure skipped].product(%w[success failure skipped]).each do |self_result, hosted_result|
        env = {"DECISION" => decision, "SELF_HOSTED" => self_result, "HOSTED" => hosted_result}
        output, status = Open3.capture2e(env, "bash", "-c", require_step.fetch("run"))
        assert_equal((twin == "self-hosted" ? self_result : hosted_result) == "success", status.success?, env.inspect)
        # ci_failure_kind.py (FOLLOWS_PATTERN) reads this annotation, so the retry judges the twin, not this job.
        twin_name = jobs.fetch(twin == "self-hosted" ? "default-simulator-self-hosted" : "default-simulator-hosted").fetch("name")
        assert_equal(status.success? ? "" : "::error::This job reports the failed job '#{twin_name}'.\n", output, env.inspect)
      end
    end
  end

  def hygiene_step(name)
    @workflow.fetch("jobs").fetch("repository-hygiene").fetch("steps").find { |step| step["name"] == name }
  end

  # A hosted runner under load fails a timing test once. The package tests and the hosted iOS tests run a failed test once
  # more; the retry reaches the job summary, and a test that fails twice still fails the job.
  def test_the_hosted_package_and_ios_tests_retry_a_failed_test_once_and_report_it
    package = @workflow.fetch("jobs").fetch("package-verification").fetch("steps").find { |step| step["id"] == "tests" }
    assert_equal({"ENCRYPTED_MEMORIES_RETRY_FAILED_TESTS" => "1"}, package.fetch("env"))
    ios_steps = @workflow.fetch("jobs").fetch("ios-verification").fetch("steps")
    ios = ios_steps.find { |step| step["id"] == "tests" }
    assert_equal "-retry-tests-on-failure -test-iterations 2", ios.dig("env", "IOS_TEST_EXTRA_XCODEBUILD_ARGS")
    report = ios_steps.find { |step| step["name"] == "Report the hosted tests that passed on a retry" }
    assert_equal true, report.fetch("continue-on-error"), "the report never changes a result"
    assert_equal "${{ runner.temp }}/ios-hosted.xcresult", report.dig("env", "RESULT")
    assert_includes report.fetch("run"), "list_retried_tests.py"
    assert_includes report.fetch("run"), "::warning title=Hosted iOS tests passed only on a retry::"
    assert_operator ios_steps.index(ios), :<, ios_steps.index(report)
    assert_includes hygiene_step("Test GitHub automation").fetch("run"), "python3 .github/scripts/test_package_test_retry.py"
  end

  # The pieces that keep the hosted runs fast and stable (#1773): the retry and evidence scripts, the simulator choice and
  # the hosted wait helpers, each with the test that the hygiene job runs. A change that removes one of them, or runs a test
  # file in no job, fails here and names it. After a deliberate change of the setup, update SETUP_FILES and
  # SETUP_TESTS_IN_HYGIENE in the same pull request: the next change is then checked against the new setup, and a piece
  # that is missing from the lists can be removed without a failure.
  SETUP_FILES = %w[
    .github/workflows/pull-request.yml .github/workflows/nightly-ui-tests.yml .github/workflows/nightly-retry.yml
    .github/workflows/duo-ui-tests.yml .github/workflows/failure-summary.yml .github/workflows/upgrade-retry.yml
    .github/scripts/ci_failure_kind.py .github/scripts/run_with_timeout_retry.py .github/scripts/package_test_retry.py
    .github/scripts/list_retried_tests.py .github/scripts/run_ui_tests_with_retry.sh .github/scripts/nightly_ui_evidence.py
    .github/scripts/release_nightly_gate.py .github/scripts/self_hosted_runner.py .github/scripts/ios_simulator.py
    .github/scripts/cancel_superseded_queue_run.py .github/scripts/queue_path_policy.py .github/scripts/check_test_rules.py
    .github/scripts/stop_after_failed_cases.py
    .github/scripts/capture_test_log.sh .github/scripts/run_with_runner_samples.sh .github/test-duration-baseline.json
    scripts/verify-ios-app-tests.sh iOSUITests/UITestApplication.swift
  ].freeze
  # Other tests pin the hygiene steps of ci_failure_kind, ci_health_summary, package_test_retry, check_test_rules and
  # report_test_durations by name, so they are not listed here.
  SETUP_TESTS_IN_HYGIENE = %w[
    test_pull_request_workflow.rb test_run_with_timeout_retry.py test_list_retried_tests.py test_run_ui_tests_with_retry.sh
    test_nightly_ui_evidence.py test_release_nightly_gate.py test_self_hosted_runner.py test_ios_test_commands.py
    test_cancel_superseded_queue_run.py test_queue_path_policy.py test_create_duo_simulator.py
  ].freeze
  SETUP_UPDATE_NOTE = "After a deliberate change, update SETUP_FILES and SETUP_TESTS_IN_HYGIENE in the same pull request, " \
                      "so that the next change is checked against the new setup."
  HOSTED_RETRY_FLAGS = "-retry-tests-on-failure -test-iterations 2"
  ML_WORKFLOW = "ml-model-release.yml"
  # The files of scripts/tests that only ML_WORKFLOW runs (`unittest discover`). The hygiene job of the merge queue runs
  # some of the other files of that folder by name, and `scripts/verify-tests.sh` runs another in the required package job.
  ML_WORKFLOW_ONLY_TESTS = %w[
    test_deactivate_ml_catalog_pair.py test_extract_ml_release_candidate.py test_ml_preview_workflow.py
    test_ml_release_prepare_step.py test_r2_request.py test_verify_apple_vision_sdk_surface.py
    test_verify_ml_release_pair.py
  ].freeze
  # Sources that these tests read and that no other path of ML_WORKFLOW lists.
  ML_WORKFLOW_PATHS = %w[
    scripts/tests/** scripts/verify-ml-release-pair.py scripts/verify-apple-vision-sdk-surface.py
  ].freeze

  # Inventory the workflow configuration. Protected commands below also run with fake executables.
  def shell_commands(text)
    text.lines.filter_map do |line|
      next unless line.match?(/\A\s*(?:bash|ruby|python3|run_phase)\s/)

      # Split at a shell comment only when it is outside a quoted argument.
      code = line[/\A(?:'[^']*'|"(?:[^"\\]|\\.)*"|\\.|[^'"\\#]|#(?!\s))*?(?=\s+#|\z)/m]
      Shellwords.split(code || line)
    end
  end

  def setup_commands(step, context, failed_command: nil)
    return [[], nil] unless evaluate(step.fetch("if", true), context)

    Dir.mktmpdir do |directory|
      log = File.join(directory, "commands")
      fake = File.join(directory, "interpreter")
      File.write(fake, <<~'PYTHON')
        #!/usr/bin/env python3
        import json, os, sys
        argv = [os.path.basename(sys.argv[0]), *sys.argv[1:]]
        keys = ("IOS_TEST_ACTION", "IOS_TEST_EXTRA_XCODEBUILD_ARGS")
        with open(os.environ["COMMAND_LOG"], "a") as log:
            print(json.dumps([argv, {key: os.environ.get(key) for key in keys}]), file=log)
        sys.exit(71 if argv == json.loads(os.environ["FAILED_COMMAND"]) else 0)
      PYTHON
      # The fake Python command must start with the real interpreter.
      python, status = Open3.capture2("python3", "-c", "import sys; print(sys.executable)")
      assert status.success?
      File.write(fake, File.read(fake).sub("#!/usr/bin/env python3", "#!#{python.strip}"))
      File.chmod(0o755, fake)
      %w[python3 ruby bash].each { |name| File.link(fake, File.join(directory, name)) }
      env = step.fetch("env", {}).transform_values(&:to_s).merge(
        "PATH" => "#{directory}:/usr/bin:/bin", "COMMAND_LOG" => log, "FAILED_COMMAND" => JSON.generate(failed_command)
      )
      body = step.fetch("run").gsub(/\$\{\{[^}]+\}\}/, "fixture")
      output, status = Open3.capture2e(env, "/bin/bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", body,
                                       chdir: directory, unsetenv_others: true)
      assert status.success?, output unless failed_command
      commands = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line) } : []
      yield directory if block_given?
      [commands, status.exitstatus]
    end
  end

  def assert_setup_command(step, command, context = {}, expected_env = nil)
    refute step.fetch("continue-on-error", false), "#{step['name']} must propagate a failure."
    commands, status = setup_commands(step, context, failed_command: command)
    record = commands.find { |argv, _env| argv == command }
    refute_nil record, "#{step['name']} no longer runs: #{command.find { |arg| arg.include?('/test_') }&.split('/')&.last || command.join(' ')}"
    assert_equal expected_env, record.last if expected_env
    assert_equal 71, status, "#{step['name']} hides a failure of #{command.join(' ')}."
  end

  def release_test_paths(root, apple)
    contract = ".github/scripts/test_release_contract.rb"
    assert_setup_command(apple, ["ruby", contract])
    # Load the same Minitest suite, run its script entry point with a fake interpreter, and record its loaded suites.
    loader = 'require ARGV.shift; puts JSON.generate($LOADED_FEATURES.grep(%r{/test_[^/]+\.rb$}))'
    command = [RbConfig.ruby, "-rjson", "-e", loader, File.join(root, contract), "-n", "test_upgrade_script_behavior"]
    body = Shellwords.join(command) + ' > release-tests'
    commands, = setup_commands({"run" => body}, {}) do |directory|
      output = File.readlines(File.join(directory, "release-tests"))
      assert output.any? { |line| line.match?(/\b1 runs?, \d+ assertions?, 0 failures/) }, output.join
      @release_test_suites = JSON.parse(output.first).map { |path| path.delete_prefix("#{root}/") }
    end
    @release_test_suites + commands.filter_map do |argv, _env|
      argv.last.delete_prefix("#{root}/") if argv.length == 2 && argv.first == "python3"
    end
  end

  def invoked_test_paths(commands)
    commands.filter_map do |words|
      words = words.drop(2) if words.first == "run_phase"
      next unless %w[bash ruby python3].include?(words.first)

      script = words.drop(1).drop_while { |word| %w[-B -I].include?(word) }.first
      script&.delete_prefix("$ROOT/") if script&.match?(%r{\A(?:\$ROOT/)?(?:\.github/scripts|scripts/tests)/test_})
    end
  end

  def discovery_patterns(commands)
    commands.filter_map do |words|
      next unless words.first(6) == %w[python3 -m unittest discover -s scripts/tests]

      case words.drop(6)
      in [] then "test*.py"
      in ["-p", pattern] then pattern
      else nil
      end
    end
  end

  def test_the_pieces_of_the_working_ci_setup_stay_in_place_and_every_test_file_runs
    root = File.expand_path("../..", __dir__)
    missing = SETUP_FILES.reject { |path| File.file?(File.join(root, path)) }
    assert_empty missing, "These files keep the hosted runs fast and stable; restore or replace them: #{missing.join(", ")}. #{SETUP_UPDATE_NOTE}"
    guard = %w[ruby .github/scripts/test_pull_request_workflow.rb]
    apple = hygiene_step("Test Apple release automation")
    github = hygiene_step("Test GitHub automation")
    assert_setup_command(apple, guard)
    assert_setup_command(github, guard + %w[-n /pieces_of_the_working_ci_setup/])
    commands, = setup_commands(github, {})
    (SETUP_TESTS_IN_HYGIENE - [File.basename(guard.last)]).each do |name|
      path = ".github/scripts/#{name}"
      interpreter = name.end_with?(".sh") ? "bash" : "python3"
      direct = [[interpreter, path]]
      direct << [interpreter, "-B", path] if interpreter == "python3"
      selected = commands.map(&:first).find { |argv| direct.include?(argv) }
      refute_nil selected, "The hygiene job no longer runs: #{name}"
      assert_setup_command(github, selected)
    end

    { "nightly-ui-tests.yml" => "iphone-duo", "duo-ui-tests.yml" => "duo-ui" }.each do |name, job|
      steps = YAML.load_file(File.join(WORKFLOWS, name), aliases: true).fetch("jobs").fetch(job).fetch("steps")
      ui_steps = steps.select { |step| step["id"] == "ui" }
      assert_equal 1, ui_steps.length, "The job #{job} of #{name} must have one UI test step."
      assert_setup_command(ui_steps.first,
                           %w[bash .github/scripts/run_ui_tests_with_retry.sh bash ./scripts/verify-ios-app-tests.sh ui],
                           {"steps.test-build.outcome" => "success"},
                           {"IOS_TEST_ACTION" => "test-without-building", "IOS_TEST_EXTRA_XCODEBUILD_ARGS" => HOSTED_RETRY_FLAGS})
    end

    files = Dir[File.join(root, ".github/scripts/test_*"), File.join(root, "scripts/tests/test_*")].sort
    workflows = Dir[File.join(root, ".github/workflows/*.yml")].to_h do |path|
      [File.basename(path), YAML.load_file(path, aliases: true).fetch("jobs").values.flat_map do |job|
        job.fetch("steps", []).flat_map { |step| shell_commands(step["run"].to_s) }
      end]
    end
    commands = workflows.values.flatten(1)
    elsewhere_commands = workflows.reject { |name, _| name == ML_WORKFLOW }.values.flatten(1)
    # test_verify_tests_script.py exercises this package gate with fake executables.
    package_gate = "scripts/tests/test_upgrade_fixture_corpus.py"
    indirect_paths = release_test_paths(root, apple) + [package_gate]
    running_paths = invoked_test_paths(commands) + indirect_paths
    runs = files.select { |path| running_paths.include?(path.delete_prefix("#{root}/")) }
    discovery_patterns(commands).each do |pattern|
      runs += files.select { |path| path.include?("/scripts/tests/") && File.fnmatch(pattern, File.basename(path)) }
    end
    elsewhere_paths = invoked_test_paths(elsewhere_commands) + indirect_paths
    elsewhere = files.select { |path| elsewhere_paths.include?(path.delete_prefix("#{root}/")) }
    only_ml = (files - elsewhere).select { |path| path.include?("/scripts/tests/") }.map { |path| File.basename(path) }
    assert_equal ML_WORKFLOW_ONLY_TESTS.sort, only_ml.sort,
                 "The test files of scripts/tests that only the workflow without a required check runs differ from ML_WORKFLOW_ONLY_TESTS. " \
                 "List a new file there, or run it in a job of the merge queue."
    ml = YAML.load_file(File.join(WORKFLOWS, ML_WORKFLOW), aliases: true)
    ml_paths = (ml["on"] || ml.fetch(true)).fetch("pull_request").fetch("paths")
    assert_empty ML_WORKFLOW_PATHS - ml_paths, "The paths of #{ML_WORKFLOW} no longer list the sources of the tests that only it runs. #{SETUP_UPDATE_NOTE}"
    assert_empty files - runs, "No job runs these test files: #{(files - runs).map { |path| path.delete_prefix("#{root}/") }.join(", ")}. #{SETUP_UPDATE_NOTE}"
  end

  def test_a_disabled_hygiene_command_does_not_count_as_running
    step = hygiene_step("Test GitHub automation")
    step["run"] = step.fetch("run").sub("python3 .github/scripts/test_list_retried_tests.py",
                                       ": # python3 .github/scripts/test_list_retried_tests.py")
    error = assert_raises(Minitest::Assertion) { test_the_pieces_of_the_working_ci_setup_stay_in_place_and_every_test_file_runs }
    assert_includes error.message, "no longer runs: test_list_retried_tests.py"
  end

  def test_setup_guard_requires_the_selected_command_to_run_all_tests_and_propagate_failure
    step = hygiene_step("Test GitHub automation")
    command = "python3 .github/scripts/test_list_retried_tests.py"
    original = step.fetch("run")
    ["#{command} -k NoMatchingTest", "if false; then\n  #{command}\nfi", "#{command} || true"].each do |replacement|
      step["run"] = original.sub(command, replacement)
      assert_raises(Minitest::Assertion) { test_the_pieces_of_the_working_ci_setup_stay_in_place_and_every_test_file_runs }
    end
    step["run"] = original.sub(command, "#{command} # isn't disabled")
    test_the_pieces_of_the_working_ci_setup_stay_in_place_and_every_test_file_runs
    step["if"] = "${{ false }}"
    assert_raises(Minitest::Assertion) { test_the_pieces_of_the_working_ci_setup_stay_in_place_and_every_test_file_runs }
  end

  def test_workflow_guard_checks_both_invocations
    step = hygiene_step("Test Apple release automation")
    step["run"] = step.fetch("run").lines.reject { |line| line.include?("test_pull_request_workflow.rb") }.join
    assert_raises(Minitest::Assertion) { test_the_pieces_of_the_working_ci_setup_stay_in_place_and_every_test_file_runs }
  end

  def test_unittest_discovery_uses_the_exact_glob_for_either_quote_style
    commands = shell_commands(<<~SH)
      : # python3 -m unittest discover -s scripts/tests
      python3 -m unittest discover -s scripts/tests -p "test_one.py"
      python3 -m unittest discover -s scripts/tests -p 'test_two.py'
    SH
    assert_equal %w[test_one.py test_two.py], discovery_patterns(commands)
  end

  def test_the_test_rule_tests_run_in_the_hygiene_job
    run = hygiene_step("Test GitHub automation").fetch("run")
    %w[test_check_test_rules.py test_report_test_durations.py].each do |file|
      assert_includes run, "python3 .github/scripts/#{file}"
      assert File.exist?(File.expand_path(file, __dir__))
    end
  end

  def test_the_test_rule_check_is_a_step_of_the_hygiene_job_and_no_new_job_or_check
    step = hygiene_step("Check the rules for new tests")
    refute_nil step
    assert_equal ["Repository hygiene"], @workflow.fetch("jobs").values.map { |job| job["name"] }.grep("Repository hygiene")
    refute step.key?("continue-on-error"), "the check must be able to fail the job"
    refute step.key?("if"), "the check runs on every event of the job"
    assert_includes step.fetch("run"), "python3 .github/scripts/check_test_rules.py"
    assert_equal "${{ github.event_name }}", step.fetch("env").fetch("EVENT_NAME")
    # Not in the list of required checks, and no job of that name exists.
    refute(@workflow.fetch("jobs").values.any? { |job| job["name"].to_s.include?("test rules") })
  end

  # Runs the real step in a repository whose head adds `added` XCTest functions. `gh` is a fake that answers the
  # pull request read with `labels`, or fails when `labels` is nil, and records that it was called.
  def run_test_rule_step(event:, labels:, added:)
    step = hygiene_step("Check the rules for new tests")
    Dir.mktmpdir do |dir|
      git = lambda do |*args|
        out, status = Open3.capture2e("git", *args, chdir: dir)
        assert status.success?, out
        out.strip
      end
      git.call("init", "-q", "-b", "main")
      git.call("config", "user.name", "Test")
      git.call("config", "user.email", "test@example.invalid")
      git.call("config", "commit.gpgsign", "false")
      FileUtils.mkdir_p(File.join(dir, ".github/scripts"))
      FileUtils.cp(File.expand_path("check_test_rules.py", __dir__), File.join(dir, ".github/scripts"))
      test_dir = File.join(dir, "Packages/Kit/Tests/SampleTests")
      FileUtils.mkdir_p(test_dir)
      File.write(File.join(test_dir, "SampleTests.swift"), "final class SampleTests: XCTestCase {\n}\n")
      git.call("add", "-A")
      git.call("commit", "-q", "-m", "base")
      base = git.call("rev-parse", "HEAD")
      body = (1..added).map { |index| "    func testCase#{index}() {\n    }\n" }.join
      File.write(File.join(test_dir, "SampleTests.swift"), "final class SampleTests: XCTestCase {\n#{body}}\n")
      git.call("add", "-A")
      git.call("commit", "-q", "-m", "head")
      head = git.call("rev-parse", "HEAD")
      bin = File.join(dir, "bin")
      Dir.mkdir(bin)
      calls = File.join(dir, "gh-calls")
      File.write(File.join(bin, "gh"), <<~SH)
        #!/bin/bash
        echo "$*" >> "#{calls}"
        #{labels.nil? ? "exit 1" : "printf '%s\\n' '#{labels}'"}
      SH
      FileUtils.chmod(0o755, File.join(bin, "gh"))
      env = {"BASE_SHA" => base, "HEAD_SHA" => head, "GH_TOKEN" => "unused", "EVENT_NAME" => event, "PR_NUMBER" => "7",
             "GITHUB_REPOSITORY" => "owner/repo", "PATH" => "#{bin}:#{ENV.fetch("PATH")}"}
      output, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: dir)
      [output, status, File.exist?(calls) ? File.read(calls) : ""]
    end
  end

  def test_a_pull_request_with_more_than_25_new_tests_needs_the_label_read_at_run_time
    output, status, calls = run_test_rule_step(event: "pull_request", labels: %w[maintenance P2], added: 26)
    refute status.success?, output
    assert_includes output, "Tests added: 26"
    assert_includes output, "test-budget"
    assert_equal "api repos/owner/repo/pulls/7 --jq [.labels[].name]\n", calls
    output, status, = run_test_rule_step(event: "pull_request", labels: %w[maintenance test-budget], added: 26)
    assert status.success?, output
    output, status, = run_test_rule_step(event: "pull_request", labels: [], added: 25)
    assert status.success?, output
  end

  def test_a_comma_inside_one_label_does_not_grant_the_test_budget
    output, status, = run_test_rule_step(event: "pull_request", labels: ["other,test-budget"], added: 26)
    refute status.success?, output
    assert_includes output, "Tests added: 26"
  end

  def test_the_budget_label_is_not_read_for_a_queue_entry_and_an_unreadable_label_list_fails_the_pull_request
    output, status, calls = run_test_rule_step(event: "merge_group", labels: nil, added: 26)
    assert status.success?, output
    assert_empty calls, "a queue entry has no labels to read"
    assert_includes output, "not enforced for this event"
    output, status, = run_test_rule_step(event: "pull_request", labels: nil, added: 1)
    refute status.success?, output
  end

  def test_the_duration_steps_only_advise_and_never_touch_the_test_results
    package = @workflow.fetch("jobs").fetch("package-verification").fetch("steps")
    ios = @workflow.fetch("jobs").fetch("ios-verification").fetch("steps")
    [[package, "Report the slowest package tests", "package-tests.log", "package"],
     [ios, "Report the slowest hosted iOS tests", "ios-hosted-tests.log", "ios"]].each do |steps, name, log, label|
      report = steps.find { |step| step["name"] == name }
      refute_nil report, name
      assert_equal true, report.fetch("continue-on-error"), name
      assert_includes report.fetch("run"), "report_test_durations.py \"$RUNNER_TEMP/#{log}\" --label #{label}"
      assert_includes report.fetch("run"), "--baseline .github/test-duration-baseline.json --check"
      tests = steps.find { |step| step["id"] == "tests" }
      if label == "ios"
        assert_includes tests.fetch("run"), "run_with_timeout_retry.py"
        assert_equal "${{ runner.temp }}/#{log}", tests.dig("env", "IOS_TEST_ATTEMPT_LOG")
      else
        assert_includes tests.fetch("run"), "capture_test_log.sh \"$RUNNER_TEMP/#{log}\""
      end
      assert_operator steps.index(tests), :<, steps.index(report), name
      refute report.key?("id"), "no later step reads the outcome of #{name}"
    end
    outputs = @workflow.fetch("jobs").fetch("package-verification").fetch("outputs")
    refute_match(/report|duration/, outputs.fetch("tests"))
    assert File.executable?(File.expand_path("capture_test_log.sh", __dir__))
  end

  def test_full_verification_uses_four_mac_runners_without_hygiene_waits
    mac_jobs = @workflow.fetch("jobs").select { |_, job| job["runs-on"] == "xcode-27" }
    primary = mac_jobs.reject { |id, _| id.end_with?("-replacement") }
    assert_equal %w[ios-ui-verification ios-verification macos-verification package-verification], primary.keys.sort
    primary.each_value { |job| assert_equal [POLICY_JOB], job.fetch("needs") }
    assert_equal %w[ios-replacement macos-replacement package-replacement], (mac_jobs.keys - primary.keys).sort
  end

  def test_replacements_only_run_for_a_proven_allocation_failure_and_repeat_the_entire_worker
    jobs = @workflow.fetch("jobs")
    %w[package ios macos].each do |platform|
      primary = jobs.fetch("#{platform}-verification")
      proof = jobs.fetch("#{platform}-allocation")
      replacement = jobs.fetch("#{platform}-replacement")
      assert_equal "#{platform}-verification", proof.fetch("needs")
      assert_equal primary.fetch("name"), proof.dig("env", "WORKER")
      assert_equal "ubuntu-24.04", proof.fetch("runs-on")
      assert_equal "${{ steps.proof.outputs.replace }}", proof.dig("outputs", "replace")
      assert_equal "#{platform}-allocation", replacement.fetch("needs")
      %w[steps outputs runs-on timeout-minutes].each { |key| assert_equal primary.fetch(key), replacement.fetch(key) }
      refute replacement.key?("continue-on-error")
      # A job that GitHub never assigned a runner to has the result "abandoned" in the needs context, not "cancelled":
      # the log of the result job iOS app tests in run 49899391604 prints WORKER_0: abandoned. A job that reached
      # its time limit or ended with the run has "cancelled". Both values must reach the read-only check, and only
      # the read-only check can cross a cancellation.
      statuses = %w[cancelled abandoned failure success skipped]
      %w[merge_group pull_request workflow_dispatch].product(statuses, [true, false]).each do |event, result, cancelled|
        context = {"github.event_name" => event, "github.run_attempt" => "1", "needs.#{platform}-verification.result" => result,
                   "cancelled()" => cancelled, "success()" => result == "success"}
        condition = proof.fetch("if")
        # Without a status function GitHub requires successful dependencies.
        eligible = result == "success" || condition.match?(/\b(?:always|cancelled|success|failure)\(\)/)
        expected = event == "merge_group" && %w[cancelled abandoned].include?(result)
        assert_equal expected, eligible && evaluate(condition, context), context.inspect
        assert_equal expected, eligible && evaluate(condition, context.except("github.run_attempt"))
      end
      %w[1 2].product([true, false]).each do |attempt, cancelled|
        context = {"github.run_attempt" => attempt, "cancelled()" => cancelled}
        proof.fetch("steps").each do |step|
          assert_equal (attempt == "1" && !cancelled), evaluate(step.fetch("if", true), context), step["name"] || step["uses"]
          refute evaluate(step.fetch("if", true), context.merge("success()" => false))
        end
      end
      %w[success skipped failure cancelled].product(%w[true false] + [nil]).each do |result, replace|
        context = {"needs.#{platform}-allocation.result" => result, "needs.#{platform}-allocation.outputs.replace" => replace}
        assert_equal (result == "success" && replace == "true"), evaluate(replacement.fetch("if"), context)
        refute evaluate(replacement.fetch("if"), context.merge("cancelled()" => true))
      end
    end
  end

  def test_required_results_use_only_the_successful_worker_and_preserve_every_output
    {"code-quality" => {"MACOS_RESULT" => "package.style"},
     "package-tests" => {"PACKAGE_RESULT" => "package.tests", "RELEASE_RESULT" => "macos.release"},
     "architecture" => {"PACKAGE_RESULT" => "package.tests", "RELEASE_RESULT" => "macos.release",
                        "IOS_RESULT" => "ios.architecture", "MACOS_RESULT" => "macos.architecture"},
     "ios-app-shell" => {"RESULT" => "ios.shell"}, "ios-app-tests" => {"RESULT" => "ios.tests"},
     "macos-app-shell" => {"SHELL_RESULT" => "macos.shell", "PROBES_RESULT" => "macos.upgrade_probes"}}.each do |id, mappings|
      gate = @workflow.fetch("jobs").fetch(id)
      mappings.each do |key, path|
        platform, output = path.split(".")
        assert_includes gate.fetch("needs"), "#{platform}-verification"
        assert_includes gate.fetch("needs"), "#{platform}-replacement"
        expression = gate.fetch("steps").first.fetch("env").fetch(key)
        states = %w[success failure cancelled abandoned skipped]
        values = [nil, "", "success", "failure"]
        states.product(states, values, values).each do |primary, replacement, first, second|
          context = {"needs.#{platform}-verification.result" => primary, "needs.#{platform}-replacement.result" => replacement,
                     "needs.#{platform}-verification.outputs.#{output}" => first, "needs.#{platform}-replacement.outputs.#{output}" => second}
          expected = (primary == "success" && first == "success") ||
                     (%w[cancelled abandoned].include?(primary) && replacement == "success" && second == "success")
          assert_equal expected, evaluate(expression, context) == "success", "#{id}: #{context}"
        end
      end
    end
  end

  def test_queue_guard_runs_only_for_pull_requests
    guard = @workflow.fetch("jobs").fetch("repository-hygiene").fetch("steps")
      .find { |step| step["run"].to_s.include?("require_merge_queue.py") }
    refute_nil guard
    assert evaluate(guard.fetch("if"), {"github.event_name" => "pull_request"})
    ["merge_group", "workflow_dispatch"].each do |event|
      refute evaluate(guard.fetch("if"), {"github.event_name" => event})
    end
    assert_includes guard.fetch("run"), '"$GITHUB_REPOSITORY"'
  end

  def test_pull_requests_skip_heavy_apple_jobs_but_keep_style
    jobs = @workflow.fetch("jobs")
    ["ios-verification", "macos-verification"].each do |id|
      condition = jobs.fetch(id).fetch("if")
      refute evaluate(condition, {"github.event_name" => "pull_request"})
      ["merge_group", "workflow_dispatch"].each do |event|
        assert evaluate(condition, {"github.event_name" => event})
      end
    end
    # The style of a pull request runs on Linux (swift-style-linux); the macOS job runs it with the tests in the queue.
    package = jobs.fetch("package-verification")
    refute evaluate(package.fetch("if"), {"github.event_name" => "pull_request"})
    tests = package.fetch("steps").find { |step| step["id"] == "tests" }
    refute evaluate(tests.fetch("if"), {"github.event_name" => "pull_request"})
  end

  # `swift test -c release` alone does not build (ModuleNotTestable), so the release compile of the tests needs
  # `-Xswiftc -enable-testing`. A test that uses a Debug-only seam outside `#if DEBUG` breaks only this build (#1101),
  # and every other gate builds Debug.
  def test_the_package_and_architecture_checks_require_both_parallel_package_verdicts
    jobs = @workflow.fetch("jobs")
    package = jobs.fetch("package-verification")
    macos = jobs.fetch("macos-verification")
    [package, macos].each do |worker|
      assert_equal ["queue-path-policy"], worker.fetch("needs")
      assert_equal 120, worker.fetch("timeout-minutes")
    end
    refute package.fetch("steps").any? { |step| step["id"] == "release-test-build" }
    steps = macos.fetch("steps")
    prepare = steps.find { |step| step["id"] == "prepare" }
    assert_equal "./.github/actions/prepare-apple-build", prepare.fetch("uses")
    assert_equal "all", prepare.fetch("with").fetch("build-profile")
    build = steps.fetch(steps.index(prepare) + 1)
    assert_equal "release-test-build", build.fetch("id")
    command = build.fetch("run").gsub(/\s*\\\n\s*/, " ")
    assert_includes command, "xcrun swift build --package-path Packages/EncryptedMemoriesKit"
    # Use the same pinned SwiftPM graph that the preparation step resolved.
    assert_includes command, '--scratch-path "$ENCRYPTED_MEMORIES_SPM_SCRATCH" --cache-path "$ENCRYPTED_MEMORIES_SWIFTPM_CACHE"'
    assert_includes command, "--force-resolved-versions"
    assert_includes command, "--build-tests -c release -Xswiftc -enable-testing"
    refute_includes command, "swift test"
    # A red Release build turns the step red: strict shell, no swallowed exit status, no continue-on-error.
    assert_includes build.fetch("run"), "set -euo pipefail"
    refute_match(/\|\||;\s*true/, command)
    refute build.key?("continue-on-error"), "The Release build must not continue on error"
    assert_includes build.fetch("if"), "!cancelled()"
    assert_operator steps.index(build), :<, steps.index { |step| step["id"] == "architecture" }
    tests = package.fetch("steps").find { |step| step["id"] == "tests" }
    assert_includes tests.fetch("run"), "bash ./scripts/verify-tests.sh"
    refute tests.key?("continue-on-error")
    # Each worker can start after its own preparation. Neither depends on the other worker.
    outcomes = %w[success failure skipped cancelled]
    {"merge_group" => true, "workflow_dispatch" => true, "pull_request" => false}.each do |event, expected|
      outcomes.each do |prepared|
        context = {"github.event_name" => event, "steps.prepare.outcome" => prepared}
        [build, tests].each do |step|
          assert_equal expected && prepared == "success", evaluate(step.fetch("if"), context), "#{event}, prepare #{prepared}"
        end
      end
    end
    outcomes.each do |release|
      context = {"steps.prepare.outcome" => "success", "steps.release-test-build.outcome" => release}
      %w[architecture shell].each do |id|
        step = steps.find { |s| s["id"] == id }
        assert_equal release == "success", evaluate(step.fetch("if"), context), "#{id} after Release #{release}"
      end
    end
    # Feed the actual worker outputs to both required checks. A skipped or cancelled build cannot pass either check.
    %w[package-tests architecture].each do |id|
      step = jobs.fetch(id).fetch("steps").first
      outcomes.product(outcomes).each do |debug, release|
        env = {"SKIP" => "false", "IOS_RESULT" => "success", "MACOS_RESULT" => "success",
               "PACKAGE_RESULT" => evaluate(package.fetch("outputs").fetch("tests"), {"steps.tests.outcome" => debug}),
               "RELEASE_RESULT" => evaluate(macos.fetch("outputs").fetch("release"), {"steps.release-test-build.outcome" => release})}
        _output, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"))
        assert_equal debug == "success" && release == "success", status.success?, "#{id}: Debug #{debug}, Release #{release}"
      end
    end
  end

  def test_simulator_build_includes_both_test_bundles
    project = YAML.load_file(File.join(WORKFLOWS, "../../project.yml"), aliases: true)
    scheme = project.fetch("schemes").fetch("EncryptedMemoriesMobileCI")
    assert_equal ["EncryptedMemoriesMobileTests", "EncryptedMemoriesMobileUITests"], scheme.fetch("test").fetch("targets")
  end

  def test_xcode_cache_measurement_has_only_one_writer
    ios = @workflow.fetch("jobs").fetch("ios-verification").fetch("steps")
      .find { |step| step["uses"] == "./.github/actions/prepare-apple-build" }
    macos = @workflow.fetch("jobs").fetch("macos-verification").fetch("steps")
      .find { |step| step["uses"] == "./.github/actions/prepare-apple-build" }
    assert_equal "false", macos.fetch("with").fetch("save-cache")
    refute macos.fetch("with").fetch("measure-cache", false)
    # A queue run saves nothing: its cache would belong to its own temporary branch, which no other run reads.
    package = @workflow.fetch("jobs").fetch("package-verification").fetch("steps")
      .find { |step| step["uses"] == "./.github/actions/prepare-apple-build" }
    [ios, package].each do |step|
      saves = step.fetch("with").fetch("save-cache")
      {"merge_group" => false, "workflow_dispatch" => true}.each do |event, expected|
        assert_equal expected, evaluate(saves, {"github.event_name" => event}), "#{event}: #{saves}"
      end
    end
    assert_includes ios.fetch("with").fetch("measure-cache"), "inputs.measure_cache"
    action = YAML.load_file(File.join(WORKFLOWS, "../actions/prepare-apple-build/action.yml"), aliases: true)
    ["Save resolved SwiftPM dependencies", "Save resolved Xcode dependencies"].each do |name|
      save = action.fetch("runs").fetch("steps").find { |step| step["name"] == name }
      assert_includes save.fetch("if"), "inputs.save-cache != 'false'", name
    end
  end

  def test_failed_ui_jobs_retain_the_complete_result_bundle
    steps = @workflow.fetch("jobs").fetch("ios-ui-verification").fetch("steps")
    ui = steps.find { |step| step["id"] == "ui" }
    upload = steps.find { |step| step["uses"].to_s.start_with?("actions/upload-artifact@") }
    refute_nil upload, "A failed UI job must retain its result bundle"
    assert_equal "failure()", upload.fetch("if")
    inputs = upload.fetch("with")
    assert_equal ui.fetch("env").fetch("IOS_TEST_RESULT_BUNDLE_PATH"), inputs.fetch("path")
    assert_equal true, inputs.fetch("include-hidden-files")
    assert_equal "warn", inputs.fetch("if-no-files-found")
    assert_equal 7, inputs.fetch("retention-days")
    assert_includes inputs.fetch("name"), "github.run_id"
    assert_includes inputs.fetch("name"), "github.run_attempt"
  end

  def test_the_ui_job_retries_only_a_runner_bootstrap_failure_and_keeps_the_gate_exact
    job = @workflow.fetch("jobs").fetch("ios-ui-verification")
    steps = job.fetch("steps")
    ui = steps.find { |step| step["id"] == "ui" }
    wrapper = "bash .github/scripts/run_ui_tests_with_retry.sh"
    assert_equal "#{wrapper} bash ./scripts/verify-ios-app-tests.sh ui", ui.fetch("run")
    %w[continue-on-error shell working-directory].each { |key| refute ui.key?(key), "The UI step must not set #{key}" }
    [@workflow["env"], job["env"], ui["env"]].compact.each do |env|
      refute env.key?("UI_TEST_MAX_RETRIES"), "The workflow keeps the retry count of the script"
    end
    assert_equal "${{ steps.ui.outcome }}", job.fetch("outputs").fetch("ui")
    # The wrapper keeps the first attempt next to this bundle, under the name that the upload step collects.
    assert_equal "${{ runner.temp }}/ios-ui.xcresult", ui.fetch("env").fetch("IOS_TEST_RESULT_BUNDLE_PATH")
    assert_equal 120, job.fetch("timeout-minutes")
    # The runner state is informational: it never decides the result, and it runs at the start and at the end.
    start = steps.find { |step| step["name"] == "Record the runner state at the start" }
    finish = steps.find { |step| step["name"] == "Record the runner state at the end" }
    assert_equal "bash .github/scripts/runner_state.sh start", start.fetch("run")
    assert_equal "bash .github/scripts/runner_state.sh end", finish.fetch("run")
    assert_equal "${{ !cancelled() }}", start.fetch("if")
    assert_equal "always()", finish.fetch("if")
    [start, finish].each do |step|
      assert_equal true, step.fetch("continue-on-error")
      assert_equal 2, step.fetch("timeout-minutes")
    end
    prepare = steps.index { |step| step["uses"] == "./.github/actions/prepare-apple-build" }
    assert_operator steps.index(start), :<, prepare
    assert_operator steps.index(finish), :>, steps.index(ui)
    # The first attempt's bundle and log are kept when a retry happened, even if the second attempt passes.
    failed = steps.find { |step| step["name"] == "Retain failed UI test results" }
    kept = steps.find { |step| step["name"] == "Retain the result of the first attempt after a retry" }
    assert_equal "${{ always() && steps.ui.outputs.retried == 'true' }}", kept.fetch("if")
    assert_equal failed.fetch("uses"), kept.fetch("uses")
    # A failed upload of the first attempt must not turn a passing retry red.
    assert_equal true, kept.fetch("continue-on-error")
    assert_includes kept.fetch("with").fetch("name"), "github.run_id"
    assert_includes kept.fetch("with").fetch("name"), "github.run_attempt"
    assert_includes kept.fetch("with").fetch("path"), "ios-ui-attempt1.xcresult"
    assert_includes kept.fetch("with").fetch("path"), "ios-ui-attempt1.log"
    # The bash test of the wrapper runs in the hygiene job.
    hygiene_steps = @workflow.fetch("jobs").fetch("repository-hygiene").fetch("steps")
    hygiene = hygiene_steps.find { |step| step["name"] == "Test GitHub automation" }
    assert_includes hygiene.fetch("run"), "bash .github/scripts/test_run_ui_tests_with_retry.sh"
  end

  def test_both_simulator_jobs_boot_the_simulator_after_prepare_and_never_depend_on_it
    %w[ios-verification ios-ui-verification].each do |name|
      job = @workflow.fetch("jobs").fetch(name)
      steps = job.fetch("steps")
      boot = steps.find { |step| step.dig("env", "IOS_TEST_ACTION") == "boot-simulator" }
      refute_nil boot, "#{name} must start the simulator"
      assert_equal "bash ./scripts/verify-ios-app-tests.sh", boot.fetch("run"), name
      # The test step reads the record of the start step and shuts down a device that it does not test.
      record = "${{ runner.temp }}/simulator-udid"
      assert_equal record, boot.fetch("env").fetch("IOS_TEST_BOOT_RECORD"), name
      test_step = steps.find { |step| step.dig("env", "IOS_TEST_ACTION") == "test-without-building" }
      assert_equal record, test_step.fetch("env").fetch("IOS_TEST_BOOT_RECORD"), name
      # A failed start never fails the job: the test run boots the simulator itself, as before.
      assert_equal true, boot.fetch("continue-on-error"), name
      assert_equal 2, boot.fetch("timeout-minutes"), name
      refute boot.key?("id"), "No step may depend on the start of the simulator in #{name}"
      assert_nil boot["if"], name
      build = steps.index { |step| step.dig("env", "IOS_TEST_ACTION") == "build-for-testing" }
      if name == "ios-verification"
        # The hosted tests job starts the simulator after the build and before the tests (#1694): a simulator that
        # idles through the compile takes memory from the compiler on a runner with 7 GiB and no swap.
        assert_operator build, :<, steps.index(boot), name
        assert_operator steps.index(boot), :<, steps.index(test_step), name
      else
        # The boot of the UI job finishes before the test bundles build.
        assert_operator steps.index(boot), :<, build, name
      end
      job.fetch("outputs", {}).each_value { |value| refute_includes value, boot.fetch("name"), name }
      steps.each { |step| refute_includes step["if"].to_s, "Start the simulator", name }
    end

    # Both jobs boot the simulator after prepare (#1165): the UI job's prepare step took 12.9, 9.1 and 11.0
    # minutes while it started the simulator before prepare, and 2.7 to 3.8 minutes in the job that boots after
    # prepare. The order is the one difference between those measurements.
    ios_steps = @workflow.fetch("jobs").fetch("ios-verification").fetch("steps")
    ios_boot = ios_steps.index { |step| step.dig("env", "IOS_TEST_ACTION") == "boot-simulator" }
    ios_prepare = ios_steps.index { |step| step["uses"] == "./.github/actions/prepare-apple-build" }
    assert_operator ios_prepare, :<, ios_boot, "The iOS job starts the simulator after prepare"

    ui_steps = @workflow.fetch("jobs").fetch("ios-ui-verification").fetch("steps")
    ui_boot = ui_steps.index { |step| step.dig("env", "IOS_TEST_ACTION") == "boot-simulator" }
    ui_prepare = ui_steps.index { |step| step["uses"] == "./.github/actions/prepare-apple-build" }
    assert_operator ui_prepare, :<, ui_boot, "The UI job starts the simulator after prepare"

    # The iOS job records the runner state before it boots, like the UI job.
    ios_start = ios_steps.find { |step| step["name"] == "Record the runner state at the start" }
    refute_nil ios_start, "The iOS job must record the runner state at the start"
    assert_equal "bash .github/scripts/runner_state.sh start", ios_start.fetch("run")
    assert_equal "${{ !cancelled() }}", ios_start.fetch("if")
    assert_equal true, ios_start.fetch("continue-on-error")
    assert_equal 2, ios_start.fetch("timeout-minutes")
    assert_operator ios_steps.index(ios_start), :<, ios_prepare, "The iOS job records the runner state before prepare"
  end

  # The runner of the iOS job lost contact with GitHub in four queue runs (#1694). The sampler prints its state into the
  # log of the steps that were running at that time. It must wrap exactly these two commands and change nothing else.
  def test_the_ios_job_samples_the_runner_during_the_build_and_the_hosted_tests
    steps = @workflow.fetch("jobs").fetch("ios-verification").fetch("steps")
    sampler = "bash .github/scripts/run_with_runner_samples.sh"
    build = steps.find { |step| step["id"] == "test-build" }
    tests = steps.find { |step| step["id"] == "tests" }
    assert_equal "#{sampler} bash ./scripts/verify-ios-app-tests.sh", build.fetch("run")
    # The hosted tests also copy their output to a log for the duration report; the sampler stays the inner command.
    # The step limit bounds both attempts of the timeout wrapper (60 minutes each): a hang is run once more, a failed test is not.
    assert_equal "${{ runner.temp }}/ios-hosted-tests.log", tests.dig("env", "IOS_TEST_ATTEMPT_LOG")
    assert_equal "python3 -I .github/scripts/run_with_timeout_retry.py 60 #{sampler} bash ./scripts/verify-ios-app-tests.sh",
                 tests.fetch("run")
    # The tests took up to 43 minutes in green runs: an attempt keeps 40 % above that, and the step holds both attempts.
    assert_equal 125, tests.fetch("timeout-minutes")
    assert_operator tests.fetch("timeout-minutes"), :>, 2 * 60
    assert_operator 60, :>=, 43 * 1.39
    # The job holds the steps before the tests (33 minutes at most), both attempts and the closing steps.
    job = @workflow.fetch("jobs").fetch("ios-verification")
    assert_equal 180, job.fetch("timeout-minutes")
    assert_operator job.fetch("timeout-minutes"), :>=, 33 + tests.fetch("timeout-minutes")
    assert_operator job.fetch("timeout-minutes"), :<, 360
    assert_equal ["test-build", "tests"], steps.select { |step| step["run"].to_s.include?("run_with_runner_samples.sh") }.map { |step| step["id"] }
    # A step with the sampler keeps its own result: no continue-on-error, and the sampler is a plain prefix of the command.
    [build, tests].each { |step| refute step.key?("continue-on-error"), step.fetch("name") }
    path = File.expand_path("run_with_runner_samples.sh", __dir__)
    assert File.executable?(path), "The sampler script must be executable"
  end

  def test_the_test_steps_keep_a_result_bundle_so_that_a_run_without_tests_fails
    {"ios-verification" => ["tests", "ios-hosted.xcresult"], "ios-ui-verification" => ["ui", "ios-ui.xcresult"]}
      .each do |name, (id, bundle)|
      step = @workflow.fetch("jobs").fetch(name).fetch("steps").find { |candidate| candidate["id"] == id }
      env = step.fetch("env")
      assert_equal "test-without-building", env.fetch("IOS_TEST_ACTION"), name
      assert_equal "1", env.fetch("IOS_TEST_PREPARED"), name
      # The script counts the executed tests in this bundle and fails the step when there are none.
      assert_equal "${{ runner.temp }}/#{bundle}", env.fetch("IOS_TEST_RESULT_BUNDLE_PATH"), name
    end
  end

  def diagnostic_steps
    steps = @workflow.fetch("jobs").fetch("ios-ui-verification").fetch("steps")
    [steps.find { |step| step["name"] == "Configure UI latency diagnostics" },
      steps.find { |step| step["id"] == "ui" },
      steps.find { |step| step["name"] == "Retain UI latency diagnostics" }]
  end

  # A deliberate, narrow exception to "do not search source files in tests": this CI contract finds the darwin-only
  # Python tests, so a new one cannot skip silently on Ubuntu. It reads decorator statements only, also when a
  # decorator is split over lines; parentheses inside its strings would confuse the line counting.
  # skipUnless(platform is darwin) and skipIf(platform is not darwin) mean "only on macOS"; skipIf(platform is darwin)
  # means "not on macOS" and needs no macOS step.
  def darwin_only_guard?(statement)
    unless_darwin = statement.match?(/skipUnless/) && statement.match?(/(==\s*|startswith\()["']darwin/i)
    if_not_darwin = statement.match?(/skipIf/) && statement.match?(/!=\s*["']darwin/i)
    unless_darwin || if_not_darwin
  end

  def darwin_guards(root)
    Dir[File.join(root, ".github/scripts/test_*.py"), File.join(root, "scripts/tests/test_*.py")].flat_map do |path|
      lines = File.readlines(path, encoding: "UTF-8")
      script = path.delete_prefix("#{root}/")
      guards = []
      index = 0
      while index < lines.length
        if lines[index] =~ /\A\s*@.*skip/i
          start = index
          statement = lines[index].dup
          depth = statement.count("(") - statement.count(")")
          while depth > 0 && index + 1 < lines.length
            index += 1
            statement << lines[index]
            depth += lines[index].count("(") - lines[index].count(")")
          end
          if darwin_only_guard?(statement)
            target = lines[(index + 1)..].find { |candidate| candidate =~ /\A\s*(def|class) \w+/ }
            flunk "#{script}:#{start + 1}: a darwin skip guard is followed by no class or method" if target.nil?
            kind, symbol = target.match(/\A\s*(def|class) (\w+)/).captures
            guards << [script, start + 1, kind, symbol]
          end
        end
        index += 1
      end
      guards
    end
  end

  def test_darwin_only_script_tests_run_in_the_macos_job_and_the_queue_requires_them
    jobs = @workflow.fetch("jobs")
    macos = jobs.fetch("macos-verification")
    steps = macos.fetch("steps")
    probes = steps.find { |step| step["id"] == "upgrade-probes" }
    refute_nil probes, "The macOS job must run the tests that skip themselves on other systems"
    # A darwin-only test class or method skips itself on Ubuntu, so only this macOS step can run it.
    root = File.expand_path("../..", __dir__)
    commands = probes.fetch("run").lines.map(&:strip)
    assert_includes commands, "set -euo pipefail"
    assert_empty commands.grep(/\|\||;|&|#/), "A probe command must not mask its exit status or run in the background"
    assert commands.drop(1).all? { |command| command.match?(%r{\Apython3 (\.github/scripts|scripts/tests)/test_\w+\.py\b}) },
      "The probe step may contain only the shell option line and the Python test commands"
    guards = darwin_guards(root)
    assert_operator guards.length, :>=, 2
    guards.each do |script, line, kind, symbol|
      pattern = if kind == "class"
        /\Apython3 #{Regexp.escape(script)}\z/ # A guarded class runs as part of its whole file.
      else
        /\Apython3 #{Regexp.escape(script)} .*\b#{Regexp.escape(symbol)}\b/
      end
      assert commands.any? { |command| command.match?(pattern) },
        "#{script}:#{line}: #{kind} #{symbol} is darwin-only but the macOS job does not run it"
    end
    checkout = steps.find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
    refute_nil checkout, "The macOS job must check out the source"
    assert_equal 0, checkout.fetch("with").fetch("fetch-depth"), "The Metal test reads pinned releases by tag"
    python = steps.find { |step| step["id"] == "python" }
    refute_nil python, "The macOS job must set up Python before the probes"
    # The exact conditions: a cancelled run reports nothing, and no earlier failure may hide the probe result.
    assert_equal "${{ !cancelled() }}", python.fetch("if")
    assert_equal "${{ !cancelled() && steps.python.outcome == 'success' }}", probes.fetch("if")
    # The same pinned action and version as the upgrade gate that runs on the same image.
    upgrade_python = YAML.load_file(File.join(WORKFLOWS, "testflight-internal.yml"), aliases: true).fetch("jobs").fetch("upgrade")
      .fetch("steps").find { |step| step["id"] == "python" }
    assert_match(/\Aactions\/setup-python@[0-9a-f]{40}\z/, python.fetch("uses"))
    assert_equal upgrade_python.fetch("uses"), python.fetch("uses")
    assert_equal upgrade_python.fetch("with").fetch("python-version"), python.fetch("with").fetch("python-version")
    assert_operator steps.index(python), :<, steps.index(probes)
    assert_equal "${{ steps.upgrade-probes.outcome }}", macos.fetch("outputs").fetch("upgrade_probes")
    gate_job = jobs.fetch("macos-app-shell")
    assert_equal "macOS app shell", gate_job.fetch("name"), "The gate must stay the required check of that name"
    gate = gate_job.fetch("steps").first
    assert_includes gate_job.fetch("needs"), "macos-replacement"
    assert_equal "${{ always() }}", gate.fetch("if"), "The probe result must report even when the app shell check fails"
    assert_includes gate_job.fetch("needs"), "macos-verification"
    # Without always(), a failing macOS job would skip the gate and the required check would never be evaluated.
    assert_equal "${{ always() && github.event_name != 'pull_request' }}", gate_job.fetch("if")
    # A shell or directory template could run nothing and still report success.
    [["probe step", probes], *gate_job.fetch("steps").map { |step| ["macOS gate step #{step["name"]}", step] }].each do |name, item|
      %w[shell working-directory].each { |key| refute item.key?(key), "The #{name} must not set #{key}" }
    end
    [["workflow", @workflow], ["macOS job", macos], ["macOS gate job", gate_job]].each do |name, item|
      refute item.key?("defaults"), "The #{name} must not set default run options"
    end
    # continue-on-error would turn a failed step into an "outcome" of success for the gate.
    { "macOS job" => macos, "Python step" => python, "probe step" => probes, "macOS gate job" => gate_job }
      .merge(gate_job.fetch("steps").to_h { |step| ["macOS gate step #{step["name"]}", step] }).each do |name, item|
      refute item.key?("continue-on-error"), "The #{name} must not set continue-on-error"
    end
  end

  def test_ui_diagnostics_default_to_disabled
    inputs = (@workflow["on"] || @workflow.fetch(true)).fetch("workflow_dispatch").fetch("inputs")
    diagnostics = inputs.fetch("collect_ui_diagnostics", {})
    assert_equal "boolean", diagnostics["type"]
    assert_equal false, diagnostics["default"]
  end

  def test_ui_diagnostics_skip_default_and_non_dispatch_runs
    configure, ui, upload = diagnostic_steps
    refute ui.fetch("env").key?("IOS_TEST_DIAGNOSTICS_PATH"), "The test command must not enable collection unconditionally"
    refute_nil configure
    ["pull_request", "merge_group", "workflow_dispatch"].each do |event|
      [nil, false, true].each do |opt_in|
        next if event == "workflow_dispatch" && opt_in == true
        context = {"github.event_name" => event, "inputs.collect_ui_diagnostics" => opt_in}
        refute evaluate(configure.fetch("if"), context), "Unexpected collector for #{event}, opt-in #{opt_in.inspect}"
        refute evaluate(upload.fetch("if"), context), "Unexpected upload for #{event}, opt-in #{opt_in.inspect}"
      end
    end
  end

  def test_ui_diagnostics_collect_and_retain_only_on_opted_in_dispatch
    configure, ui, upload = diagnostic_steps
    refute_nil configure
    refute_nil upload
    context = {"github.event_name" => "workflow_dispatch", "inputs.collect_ui_diagnostics" => true}
    assert evaluate(configure.fetch("if"), context)
    assert evaluate(upload.fetch("if"), context)
    assert_equal true, configure["continue-on-error"], "Diagnostic setup errors must not fail the UI job"
    assert_equal true, upload.fetch("continue-on-error")
    assert_equal 7, upload.fetch("with").fetch("retention-days")
    assert_equal "warn", upload.fetch("with").fetch("if-no-files-found")
    Dir.mktmpdir("ui-diagnostic-workflow") do |directory|
      context["runner.temp"] = directory
      environment_file = File.join(directory, "github-env")
      variables = configure.fetch("env").transform_values do |value|
        value.gsub(/\$\{\{.*?\}\}/) { |expression| evaluate(expression, context).to_s }
      end
      output, status = Open3.capture2e(variables.merge("GITHUB_ENV" => environment_file), "bash", "-c", configure.fetch("run"))
      assert status.success?, output
      exported = File.readlines(environment_file, chomp: true).to_h { |line| line.split("=", 2) }
      expected_path = upload.fetch("with").fetch("path").gsub(/\$\{\{.*?\}\}/) { |expression| evaluate(expression, context).to_s }
      assert_equal expected_path, exported.fetch("IOS_TEST_DIAGNOSTICS_PATH")
      refute ui.fetch("env").key?("IOS_TEST_DIAGNOSTICS_PATH"), "The test command must retain the conditional exported value"
    end
  end


  # A GitHub outage or a package host that times out fails a setup step for a moment. The SDK restore and both package
  # graph resolves run up to three times with a delay; a failure that repeats still fails the step.
  def run_setup_step(name, calls_before_success:, command_match:)
    step = reviewed_xcode_action.fetch("runs").fetch("steps").find { |candidate| candidate["name"] == name }
    Dir.mktmpdir do |directory|
      root = File.expand_path("../..", WORKFLOWS)
      bin = File.join(directory, "bin")
      FileUtils.mkdir_p(bin)
      calls = File.join(directory, "calls")
      stub = "#!/bin/bash\nprintf '%s\\n' \"$(basename \"$0\") $*\" >> \"$CALLS\"\n" \
             "n=$(grep -c . \"$CALLS\"); [[ $n -ge $CALLS_BEFORE_SUCCESS ]]\n"
      %w[swift xcodegen xcrun].each { |tool| File.write(File.join(bin, tool), stub) }
      File.write(File.join(bin, "sleep"), "#!/bin/bash\necho \"$1\" >> \"$SLEEPS\"\n")
      FileUtils.chmod(0o755, Dir[File.join(bin, "*")])
      sdk_script = File.join(directory, "update-proton-sdk.sh")
      File.write(sdk_script, "#!/bin/bash\nprintf 'update %s\\n' \"$1\" >> \"$CALLS\"\nn=$(grep -c . \"$CALLS\"); [[ $n -ge $CALLS_BEFORE_SUCCESS ]]\n")
      FileUtils.chmod(0o755, sdk_script)
      run = step.fetch("run").sub("./scripts/update-proton-sdk.sh", sdk_script)
      env = {"PATH" => "#{bin}:#{ENV.fetch("PATH")}", "CALLS" => calls, "SLEEPS" => File.join(directory, "sleeps"),
             "CALLS_BEFORE_SUCCESS" => calls_before_success.to_s, "SDK_VERSION" => "1.2.3",
             "ENCRYPTED_MEMORIES_BUILD_ROOT" => File.join(directory, "build"), "GITHUB_WORKSPACE" => root}
      out, status = Open3.capture2e(env, "bash", "-c", run, chdir: root)
      recorded = File.exist?(calls) ? File.read(calls).split("\n").grep(command_match) : []
      sleeps = File.exist?(File.join(directory, "sleeps")) ? File.read(File.join(directory, "sleeps")).split : []
      [out, status, recorded, sleeps]
    end
  end

  def test_the_sdk_restore_runs_up_to_three_times_with_a_growing_delay_and_still_fails_when_it_keeps_failing
    name = "Restore reviewed Proton Drive SDK"
    out, status, recorded, sleeps = run_setup_step(name, calls_before_success: 3, command_match: /^update/)
    assert status.success?, out
    assert_equal ["update 1.2.3"] * 3, recorded
    assert_equal %w[10 20], sleeps
    _out, status, recorded, sleeps = run_setup_step(name, calls_before_success: 4, command_match: /^update/)
    refute status.success?, "a failure that repeats three times fails the step"
    assert_equal 3, recorded.length
    assert_equal %w[10 20], sleeps
    out, status, recorded, sleeps = run_setup_step(name, calls_before_success: 1, command_match: /^update/)
    assert status.success?, out
    assert_equal [1, []], [recorded.length, sleeps], "a restore that works runs once and waits for nothing"
  end

  def test_the_swiftpm_graph_resolve_runs_up_to_three_times_and_checks_the_resolved_file_after_it
    name = "Resolve the pinned SwiftPM graph"
    step = reviewed_xcode_action.fetch("runs").fetch("steps").find { |candidate| candidate["name"] == name }
    run = step.fetch("run")
    assert_match(/retry_command 3 10 "Resolving the SwiftPM graph" -- swift package/, run)
    assert_operator run.index("retry_command 3 10"), :<, run.index("git diff --exit-code -- Packages/EncryptedMemoriesKit/Package.resolved")
    out, _status, recorded, sleeps = run_setup_step(name, calls_before_success: 2, command_match: /^swift/)
    refute_includes out, "retry_command: command not found"
    assert_equal 2, recorded.length, out
    assert_equal %w[10], sleeps
    assert_includes out, "Resolving the SwiftPM graph failed on attempt 1/3"
    xcode = reviewed_xcode_action.fetch("runs").fetch("steps").find { |candidate| candidate["name"] == "Resolve the pinned Xcode graph" }
    assert_includes xcode.fetch("run"), 'retry_command 3 10 "Resolving the Xcode package graph" -- encryptedmemories_resolve_xcode_packages EncryptedMemoriesMobile EncryptedMemories.xcodeproj'
  end

  def reviewed_xcode_action
    YAML.load_file(File.join(WORKFLOWS, "../actions/prepare-apple-build/action.yml"), aliases: true)
  end

  def run_reviewed_xcode_check(output, exit_code: 0, directory_present: true, stderr_output: "")
    action = reviewed_xcode_action
    step = action.fetch("runs").fetch("steps").find { |s| s.fetch("name", "").start_with?("Check the pinned Xcode") }
    Dir.mktmpdir do |directory|
      bin = File.join(directory, "bin")
      FileUtils.mkdir_p(bin)
      developer = File.join(directory, "SelectedXcode.app", "Contents", "Developer")
      FileUtils.mkdir_p(developer) if directory_present
      calls = File.join(directory, "xcode-calls")
      executable = File.join(bin, "xcodebuild")
      File.write(executable, "#!/bin/bash\nprintf 'call\\n' >> \"$XCODE_CALLS\"\nprintf '%s' \"$FAKE_XCODE_OUTPUT\"\nprintf '%s' \"$FAKE_XCODE_STDERR\" >&2\nexit \"$FAKE_XCODE_EXIT\"\n")
      FileUtils.chmod(0o755, executable)
      environment_file = File.join(directory, "environment")
      environment = {
        "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "DEVELOPER_DIR" => developer,
        "EXPECTED_XCODE_VERSION" => action.fetch("inputs").fetch("xcode-version").fetch("default"),
        "EXPECTED_XCODE_BUILD" => action.fetch("inputs").fetch("xcode-build", {}).fetch("default", ""),
        "GITHUB_ENV" => environment_file, "GITHUB_STEP_SUMMARY" => File.join(directory, "summary"),
        "XCODE_CALLS" => calls, "FAKE_XCODE_OUTPUT" => output, "FAKE_XCODE_EXIT" => exit_code.to_s, "FAKE_XCODE_STDERR" => stderr_output
      }
      stdout, stderr, status = Open3.capture3(environment, "bash", "-c", step.fetch("run"),
        chdir: File.expand_path("../..", WORKFLOWS))
      yield stdout, stderr, status, File.exist?(calls),
        (File.exist?(environment_file) ? File.read(environment_file) : ""), developer
    end
  end

  def test_reviewed_xcode_check_accepts_exact_version_and_build
    run_reviewed_xcode_check("Xcode 27.1\nBuild version 27A9275\n") do |stdout, stderr, status, called, exports, developer|
      assert status.success?, stderr
      assert called
      assert_includes stdout, "Build version 27A9275"
      assert_equal "DEVELOPER_DIR=#{developer}\n", exports
    end
  end

  def test_reviewed_xcode_check_rejects_a_wrong_or_missing_version
    ["Xcode 27.0\nBuild version 27A9275\n", "Xcode 27.2\nBuild version 27B48\n", "Build version 27A9275\n", ""].each do |output|
      run_reviewed_xcode_check(output) do |_stdout, stderr, status, called, exports, _developer|
        refute status.success?, output.inspect
        assert called
        assert_includes stderr, "expected Xcode '27.1'"
        assert_empty exports
      end
    end
  end

  # The hosted image replaces the build of an Xcode version without notice. A different build of the reviewed version is
  # recorded and warned about, and it never fails a job.
  def test_reviewed_xcode_check_only_warns_about_another_build_of_the_reviewed_version
    ["Xcode 27.1\nBuild version 27A9269\n", "Xcode 27.1\nBuild version 27A99999\n", "Xcode 27.1\n"].each do |output|
      run_reviewed_xcode_check(output) do |stdout, stderr, status, called, exports, developer|
        assert status.success?, output.inspect + stderr
        assert called
        assert_includes stdout, "::warning title=Xcode build differs from the reviewed build::"
        assert_includes stdout, "the reviewed build is '27A9275'"
        assert_equal "DEVELOPER_DIR=#{developer}\n", exports
      end
    end
  end

  def test_reviewed_xcode_check_rejects_a_failed_command_and_missing_directory
    run_reviewed_xcode_check("Xcode 27.1\nBuild version 27A9275\n", exit_code: 7) do |_out, err, status, called, exports, _dir|
      refute status.success?
      assert called
      assert_includes err, "xcodebuild -version failed"
      assert_empty exports
    end
    run_reviewed_xcode_check("Xcode 27.1\nBuild version 27A9275\n", directory_present: false) do |_out, err, status, called, exports, _dir|
      refute status.success?
      refute called
      assert_includes err, "developer directory is missing"
      assert_empty exports
    end
  end

  # Runs a shell body from the repository root with a fake xcodebuild that reports `output`.
  def run_with_fake_xcodebuild(body, output, extra_env = {})
    Dir.mktmpdir do |directory|
      bin = File.join(directory, "bin")
      FileUtils.mkdir_p(bin)
      developer = File.join(directory, "SelectedXcode.app", "Contents", "Developer")
      FileUtils.mkdir_p(developer)
      calls = File.join(directory, "xcode-calls")
      executable = File.join(bin, "xcodebuild")
      File.write(executable, "#!/bin/bash\nprintf 'call\\n' >> \"$XCODE_CALLS\"\nprintf '%s' \"$FAKE_XCODE_OUTPUT\"\n")
      FileUtils.chmod(0o755, executable)
      github_output = File.join(directory, "github-output")
      environment = {
        "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "DEVELOPER_DIR" => developer, "GITHUB_OUTPUT" => github_output,
        "XCODE_CALLS" => calls, "FAKE_XCODE_OUTPUT" => output,
        # nil removes the variable, so an expectation that a case omits is unset, not inherited from the test run.
        "EXPECTED_XCODE_VERSION" => nil, "EXPECTED_XCODE_BUILD" => nil
      }.merge(extra_env)
      stdout, stderr, status = Open3.capture3(environment, "bash", "-c", body, chdir: File.expand_path("../..", WORKFLOWS))
      yield stdout, stderr, status, File.exist?(calls), (File.exist?(github_output) ? File.read(github_output) : "")
    end
  end

  def test_toolchain_script_rejects_an_empty_or_missing_expectation
    pins = reviewed_xcode_action.fetch("inputs")
    version = pins.fetch("xcode-version").fetch("default")
    build = pins.fetch("xcode-build").fetch("default")
    output = "Xcode #{version}\nBuild version #{build}\n"
    [{ "EXPECTED_XCODE_VERSION" => "", "EXPECTED_XCODE_BUILD" => build },
     { "EXPECTED_XCODE_VERSION" => version, "EXPECTED_XCODE_BUILD" => "" },
     { "EXPECTED_XCODE_VERSION" => "", "EXPECTED_XCODE_BUILD" => "" },
     { "EXPECTED_XCODE_BUILD" => build },
     { "EXPECTED_XCODE_VERSION" => version },
     {}].each do |expectation|
      run_with_fake_xcodebuild("bash .github/scripts/verify_xcode_toolchain.sh", output, expectation) do |_out, err, status, called, _key|
        refute status.success?, expectation.inspect
        refute called, expectation.inspect
        assert_includes err, "EXPECTED_XCODE_VERSION or EXPECTED_XCODE_BUILD is missing or empty"
      end
    end
    # A value of only whitespace is no pin either: it never equals the reported version or build.
    [{ "EXPECTED_XCODE_VERSION" => " ", "EXPECTED_XCODE_BUILD" => build },
     { "EXPECTED_XCODE_VERSION" => "\t", "EXPECTED_XCODE_BUILD" => "\n" }].each do |expectation|
      run_with_fake_xcodebuild("bash .github/scripts/verify_xcode_toolchain.sh", output, expectation) do |_out, err, status, _called, _key|
        refute status.success?, expectation.inspect
        assert_includes err, "expected Xcode '"
      end
    end
    run_with_fake_xcodebuild("bash .github/scripts/verify_xcode_toolchain.sh", output,
      "EXPECTED_XCODE_VERSION" => version, "EXPECTED_XCODE_BUILD" => build) do |_out, err, status, called, _key|
      assert status.success?, err
      assert called
    end
  end

  def test_the_action_inputs_are_the_only_place_that_writes_the_expected_xcode
    pins = reviewed_xcode_action.fetch("inputs")
    version = pins.fetch("xcode-version").fetch("default")
    build = pins.fetch("xcode-build").fetch("default")
    script = File.read(File.join(WORKFLOWS, "../scripts/verify_xcode_toolchain.sh"))
    refute_includes script, build
    refute_includes script, version
    upgrade = YAML.load_file(File.join(WORKFLOWS, "testflight-internal.yml"), aliases: true).fetch("jobs").fetch("upgrade").fetch("steps")
    toolchain = upgrade.find { |step| step["id"] == "toolchain" }
    refute_includes toolchain.fetch("run"), build
    refute_includes toolchain.fetch("run"), version
    # The upgrade job has no copy of the pins: it reads the action's defaults, so a changed pin reaches it.
    run_with_fake_xcodebuild(toolchain.fetch("run"), "Xcode #{version}\nBuild version #{build}\n") do |_out, err, status, called, key|
      assert status.success?, err
      assert called
      assert_match(/\Akey=\h{64}-\S+\n\z/, key)
    end
    run_with_fake_xcodebuild(toolchain.fetch("run"), "Xcode 27.0\nBuild version #{build}\n") do |_out, err, status, _called, key|
      refute status.success?
      assert_includes err, "expected Xcode '#{version}'"
      assert_empty key
    end
    # Another build of the reviewed version goes on: the key of the caches changes with it, and the run warns.
    run_with_fake_xcodebuild(toolchain.fetch("run"), "Xcode #{version}\nBuild version 27A0000\n") do |out, err, status, _called, key|
      assert status.success?, err
      assert_includes out, "Xcode build differs from the reviewed build"
      assert_match(/\Akey=\h{64}-\S+\n\z/, key)
    end
  end

  def test_hosted_workflows_select_the_reviewed_xcode_and_upgrade_checks_before_cache
    developer = "/Applications/Xcode_27.1.app/Contents/Developer"
    %w[pull-request.yml testflight-internal.yml dependency-cache.yml].each do |name|
      workflow = YAML.load_file(File.join(WORKFLOWS, name), aliases: true)
      assert_equal developer, workflow.fetch("env").fetch("DEVELOPER_DIR"), name
    end
    action = reviewed_xcode_action
    assert_equal "27.1", action.fetch("inputs").fetch("xcode-version").fetch("default")
    assert_equal "27A9275", action.fetch("inputs").fetch("xcode-build").fetch("default")
    check = action.fetch("runs").fetch("steps").find { |step| step.fetch("name", "").start_with?("Check the pinned Xcode") }
    assert_equal developer, check.fetch("env").fetch("DEVELOPER_DIR")
    package = @workflow.fetch("jobs").fetch("package-verification").fetch("steps")
    assert_equal "sudo xcode-select --switch /Applications/Xcode_27.1.app",
      package.find { |step| step.fetch("name", "").start_with?("Select Xcode") }.fetch("run")
    upgrade = YAML.load_file(File.join(WORKFLOWS, "testflight-internal.yml"), aliases: true).fetch("jobs").fetch("upgrade").fetch("steps")
    toolchain = upgrade.find { |step| step["id"] == "toolchain" }
    assert_includes toolchain.fetch("run"), "bash .github/scripts/verify_xcode_toolchain.sh"
    assert_operator upgrade.index(toolchain), :<, upgrade.index { |step| step["id"] == "cache" }
    cache_inputs = action.fetch("runs").fetch("steps").find { |step| step["id"] == "dependency-cache-key" }.fetch("run")
    assert_includes cache_inputs, ".github/scripts/verify_xcode_toolchain.sh"
    assert_includes cache_inputs, '$xcode_version-$xcode_build'
    warm = YAML.load_file(File.join(WORKFLOWS, "dependency-cache.yml"), aliases: true)
    events = warm["on"] || warm.fetch(true)
    assert_includes events.fetch("push").fetch("paths"), ".github/scripts/verify_xcode_toolchain.sh"
  end

  def test_reviewed_xcode_check_retains_stdout_and_stderr_when_command_fails
    stdout_marker = "xcodebuild stdout diagnostic before failure"
    stderr_marker = "xcodebuild stderr diagnostic before failure"
    run_reviewed_xcode_check("#{stdout_marker}\n", exit_code: 7, stderr_output: "#{stderr_marker}\n") do |stdout, stderr, status, called, exports, _developer|
      refute status.success?
      assert called
      assert_includes stderr, stderr_marker
      assert_includes stderr, "xcodebuild -version failed"
      assert_empty exports
      assert_includes stdout, stdout_marker
    end
  end
end
