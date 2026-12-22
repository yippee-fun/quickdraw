## [0.2.0] - Unreleased

Quickdraw has been rewritten since 0.1.0, so test files need changing:

- Tests go in a class: `class ThingTest < Quickdraw::Test`. Files no longer run in an anonymous class.
- `expect` and its matchers are gone. Use assertions, such as `assert_equal` and `assert_raises`.
- `test(skip: true)` is gone. Call `skip` in the test, which stops there and is reported as skipped.
- Tests run in worker processes, one thread each, in a random order.

The [README](README.md) covers what's new, including properties, fuzzing, mutation testing, coverage, browser tests and Rails.

More recently:

- Once run history says how much work a run is, workers with two seconds or more of it each run tests with YJIT. `--[no-]yjit` or `config.yjit` overrides that.
- The `qt` executable is now `qd`.
- `qd` leaves browser tests (`config.browser`'s) out unless they're named by file, failing with `--failed`, or asked for with `--browser`, and says how many files it left out. `qd browser` runs only browser tests, and `qd all` runs everything. `config.browser(…, by_default: true)` keeps them in a plain run.
- A test that finishes without making an assertion fails, unless it skips. A test without a block is still pending. The summary no longer counts tests without assertions, and JSON drops `without_assertions`.
- The last run is kept as `.quickdraw/last-run.jsonl`, written as problems are found, with the Ruby, platform and arguments it ran with. `qd last --from FILE` reads one kept elsewhere, such as a CI artifact.
- When `assert_raises` or `refute_raises` fails because of an unexpected error, the failure shows that error's message and backtrace, not only its class.
- GitHub Actions annotations' messages start with the test's name and location, and indent their other lines.
- With `config.rails` on PostgreSQL, each worker's databases are copies of a template database that holds the schema and every fixture set, built once and kept until either changes.
- A run with fewer files than workers starts a worker for each file, and the rest once a file has enough tests waiting for them to share, so running one file no longer starts a worker for every core.
- `qd mutate` also mutates the blocks given to calls directly in a class or module, such as a DSL's `visit Node do |node| … end`, making the call again with each change, and runs each change against only the tests that run the block.
- `after_tests` defines a test that runs once the class's other tests have passed, in whichever workers, with what they `gather`ed.
- Running and reporting each test costs less: 20,000 trivial tests on four workers take about a fifth less time.
- While there are more files to load than workers, a file's quick tests run in fewer batches, so a run of many files takes about a tenth less time.
- Quickdraw keeps its own code compiled in `~/.cache/quickdraw` (or `$XDG_CACHE_HOME`), so runs start about 25ms sooner. Not on CI, or with Rubies other than CRuby.
- `qd` runs only the tests an edit could affect. It records the methods, files and environment variables each test uses, and leaves out those that passed and use nothing that's changed, saying how many. `--no-reuse` runs them all, as CI always does, and `config.reuse = false` turns it off. JSON's `finish` event has the count as `reused`.

## [0.1.0] - 2023-02-19

- Initial release
