# Contributing to MonkeySSH

Thank you for your interest in contributing to MonkeySSH! This document provides guidelines and instructions for contributing.

## Code of Conduct

Be respectful and constructive in all interactions.

## Getting Started

### Prerequisites

- Flutter 3.x or later
- Go (the exact MonkeyMux packaging toolchain is pinned in its `go.mod`)
- Git
- Your preferred IDE (VS Code, Android Studio, IntelliJ)

### Setup

1. Fork the repository
2. Clone your fork:
   ```bash
   git clone https://github.com/YOUR_USERNAME/monkeyssh.git
   cd monkeyssh
   ```
3. Add upstream remote:
   ```bash
   git remote add upstream https://github.com/depoll/monkeyssh.git
   ```
4. Install git hooks and dependencies (builds/restores MonkeyMux assets and runs `flutter pub get` in parallel):
   ```bash
   ./scripts/setup.sh
   ```
5. Run the app:
   ```bash
   flutter run
   ```

## Development Workflow

### Branching

- `main` - Stable development branch and pull request target
- `feature/*` - Feature branches
- `fix/*` - Bug fix branches

### Making Changes

1. Create a new branch from `main`:
   ```bash
   git checkout main
   git pull upstream main
   git checkout -b feature/your-feature-name
   ```

2. Make your changes following our coding standards

3. Write tests for new functionality

4. Ensure local checks cover your change:
   ```bash
   # Fast inner-loop check (changed files: parallel format, daemon-backed analyze, mapped tests)
   ./scripts/dev_check.sh

   # Or check the entire repository (parallel format across all Dart dirs + full analyze)
   ./scripts/dev_check.sh --all --format --analyze

   # Format only your source directories (avoid `dart format .` when build/ or third_party/ exist)
   dart format lib test tool integration_test test_driver

   # Regenerate Drift database code (scoped via build.yaml to lib/data/database/database.dart)
   dart run build_runner build --delete-conflicting-outputs

   # Run tests relevant to the changed behavior
   flutter test --no-pub test/path/to/relevant_test.dart
   ```

   `scripts/setup.sh` installs delegating `pre-commit` and `pre-push` hooks backed by a per-worktree Dart analysis daemon (`scripts/dart_analyze_fast.py`). Run the full `flutter test --no-pub` suite locally for broad or high-risk changes. CI runs the full suite once the pull request gets the `ready-for-ci` label.

5. Commit your changes:
   ```bash
   git add .
   git commit -m "feat: add your feature description"
   ```

6. Push and create a Pull Request:
   ```bash
   git push origin feature/your-feature-name
   ```

### Store Screenshots and Demo Videos

Screenshots, App Previews and demo videos are not committed. They are generated
locally with real simulators and agent CLIs and published to the `store-assets`
release. See [docs/store-assets-prompt.md](docs/store-assets-prompt.md) for the
commands, checks, sizes and locations.

### One-shot release prep

Agents can run the full prepare/ship flow via:

```text
/prepare-release
/prepare-release --ship
/prepare-release --media-only --sync
```

See `.agents/skills/prepare-release/SKILL.md`.

### Commit Messages

Follow [Conventional Commits](https://www.conventionalcommits.org/):

- `feat:` - New feature
- `fix:` - Bug fix
- `docs:` - Documentation changes
- `style:` - Formatting, no code change
- `refactor:` - Code restructuring
- `test:` - Adding/updating tests
- `chore:` - Maintenance tasks

Examples:
```
feat: add SSH key generation
fix: resolve connection timeout on slow networks
docs: update README with build instructions
test: add unit tests for host repository
```

## Coding Standards

### Dart/Flutter

- Follow [Effective Dart](https://dart.dev/guides/language/effective-dart)
- Use `dart format` for consistent formatting
- Prefer `const` constructors where possible
- Use meaningful variable and function names
- Document public APIs with dartdoc comments

### Architecture

- Follow the established project structure
- Keep widgets small and focused
- Use Riverpod for state management
- Place business logic in services/repositories

### Testing

- Write unit tests for business logic
- Write widget tests for UI components
- Test edge cases and error conditions

## Pull Request Process

1. Ensure your PR targets the `main` branch
2. Link any related issues
3. Ensure CI checks pass
4. Request review from maintainers
5. Address review feedback promptly

### PR Checklist

- [ ] Code follows project style guidelines
- [ ] Tests added/updated for changes
- [ ] Documentation updated if needed
- [ ] No breaking changes (or clearly documented)
- [ ] CI checks pass

## Reporting Issues

### Bug Reports

Include:
- Flutter version (`flutter --version`)
- Platform (iOS, Android, macOS, Windows, Linux)
- Steps to reproduce
- Expected vs actual behavior
- Screenshots/logs if applicable

### Feature Requests

Include:
- Clear description of the feature
- Use case / motivation
- Proposed implementation (optional)

## Releases & Deployment

- **PR Preview Builds**: Adding the `ready-for-ci` label to a PR builds a `private` preview and posts a downloadable APK. Comment `/deploy` on the PR to queue the current preview SHA for TestFlight + Play internal deployment, or run `Deploy PR Preview` manually from the Actions tab. The deploy workflow reuses preview artifacts when their build number is still newer than the last deployed private build; otherwise it rebuilds with a fresh build number first.
- **Production Releases**: Create a GitHub Release with a `vX.Y.Z` tag, or use the manual workflow dispatch. This deploys the `production` flavor to the App Store and Play Store.
- **Flavors**: The app has two build flavors — `private` (for testing) and `production` (for store releases). See [docs/deployment.md](docs/deployment.md).

### Building flavors locally

For iOS release validation, use Xcode 27.1, which CI and release builds select (`/Applications/Xcode_27.1.app` on the `xcode-27` image):

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # Xcode 27.1
```

Do not validate with side-by-side Xcode versions unless their iOS runtime is installed.

```bash
# Fast local single-ABI Android debug build (auto-detects JDK 17)
./scripts/dev_check.sh --android-debug

# Release flavor builds
flutter build apk --flavor private --release --target-platform android-arm64
flutter build apk --flavor production --release
flutter build ios --flavor private --release --no-codesign
flutter build ios --flavor production --release --no-codesign
```

## Questions?

Open a GitHub Discussion for questions or ideas.

Thank you for contributing! 🎉
