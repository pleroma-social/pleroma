# Pleroma Backend (BE) contributing guidelines

The following are guidelines for contributing to Pleroma BE.
They are not to be taken as firm rules, but rather as guidelines aiming to ensure maintainability of Pleroma, ease reviewing merge requests from contributors and ease support of Pleroma.
As such, deviating from these guidelines in certain scenarios is permissible according to the SHOULD, MUST, NEVER and NOT keywords.
Not adhering to these guidelines, or deviating too much, may result in an MR taking longer to review by a maintainer, or a maintainer requiring corrective changes to be made prior to review.

## LLM (AI) usage

Usage of LLMs in Pleroma BE is permitted provided that their output conforms to the following guidelines below.
Attribution via the `Co-Authored-By` or `Assisted-By` fields in commit messages, or by specifying it in an issue/merge request is not required.

## Commits

* Every commit MUST be buildable on its own and adhere to the following:
  - New compiler warnings MUST NOT be emitted by the latest supported Elixir release by Pleroma BE (see `docs/installation/erlang_elixir_requirements.include`).
  - New `mix format --check-formatted` linter warnings MUST NOT be emitted by the oldest supported Elixir release by Pleroma BE. [^1]
    - If a commit was made, amend it or fix all of the linter warnings in a single commit with the commit message: lint
  - `mix analyze` SHOULD exit with code 0. Certain warnings output is expected, so only abide by the exit code. [^1]
    - If a commit was made, amend it or fix all of the linter warnings in a single commit with the commit message: lint
  - New public functions in a module SHOULD have their `@spec` attribute written properly.
* Commits SHOULD be confined into modules they change and their respective tests unless either of the following applies:
  - Changes made in a module cause build failures/warnings in another module. In this case the build issue SHOULD be fixed in the same commit. [^1]
  - Changes made in a module cause test failures for other modules. In this case the test failures SHOULD be addressed in the same commit. [^1]
  - You are fixing small issues spread around multiple modules, in which case a commit spreading multiple modules is preferable to many very small commits changing only a few lines per module.
* Large monolithic commits making changes in multiple modules to fix an overarching issue MUST be logically split into multiple commits adhering to all commit guidelines.
* Large commits to a single module SHOULD be split into multiple smaller ones adhering to all commit guidelines.
* Commits introducing a new Pleroma module MUST be completely separate. First introduce the module in a commit and then wire the module into the codebase in one or more commits adhering to all commit guidelines.
* New modules, features, or fixes MUST also include tests for these changes.
  - Ideally tests SHOULD be implemented in the same commits as new modules/feature/fixes are added, but doing so later is permitted.

[^1] These will be tested by CI after submitting an MR and pipeline approval from a maintainer.

### Commit message formatting

* The first line (subject) of a commit message MUST fit into the Git 72 character limit.
* The first line (subject) of a commit message MUST adhere to the following:
  - If the commit is confined to a single module and its tests (or fixes tests in other modules due to the changes made), the message MUST be prefixed with the name of the module and a colon (not the full path of the module). [^2]
  - If the commit fixes multiple small issues spread over multiple modules, the message MUST start with the name of an overarching module. [^3]
  - If the commit is related to a dependency of Pleroma, the message MUST start with the name of the dependency and a colon. [^4]
  - If the commit changes documentation, either in the modules themselves or in the `docs` directory, the message MUST be prefixed with `Docs:`.
  - Prefixes such as `fix(something)` or `chore(something)` MUST NEVER be used.
  - Otherwise write a concise message to the best of your ability conforming to the character limits.
* The body of the commit message MUST be wrapped according to the Git 72 character limit.
* The body of the commit message SHOULD contain no message beyond the subject unless either of the following applies:
  - The subject is not clear enough due to the length limit in which case:
    - Write a concise explanation why the changes were made, why they were made this way.
    - If the commit is fixing a security issue, describe in a concise way how the previous code was broken and in what case.
    - Avoid long commit message spanning multiple paragraphs unless needed to properly explain the changes (they can't be described in a brief way).

[^2] Examples include:
* `Upload: Fixed failure to store uploaded file`
* `Transmogrifier: Fixed Object addressing with Objects using as:Public`

[^3] Examples include:
* `HTTP: Fixed bad URI encoding for certain requests`
* `ReverseProxy: Enforce redirect following in clients`

[^4] Examples include:
* `Gun: Implemented SOCKSv5 support`
* `Phoenix: Bumped version to vX.Y.Z fixing issue ABCD`

## Merge requests

The description of a merge request (MR) MUST include the following:
* A list of changes made to modules.
* At least a single changelog entry in `changelog.d` according to the guideline in the MR template.
* If the MR fixes an issue, a description of what and how something was broken.
* If the MR implements a new feature, a description of the feature and rationale behind it.

The description of an MR SHOULD be small and concise while still correctly describing everything it contains.
Avoid long-winded descriptions if possible.

## Writing tests

* The `test/support` directory has useful helpers for writing tests. And it likely has most of what you need.
* If you are extending an already existing test file, keep its structure and do not make extensive structure changes.
  - Structure changes are welcome as a separate cleanup MR.
* If you are writing helpers in the test suite, consider creating or modifying files in the `test/support` instead, if other parts of the test suite would benefit from them.
