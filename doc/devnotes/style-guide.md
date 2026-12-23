# Documark Code Style Guide

This guide records the shared conventions for Ruby code in Documark. The [RuboCop configuration](../../.rubocop.yml) enforces the conventions it can check automatically.

## Ruby compatibility

Documark currently supports Ruby 3.2, 3.3, 3.4, and 4.0. Write code compatible with the oldest supported version. The gemspec declares the minimum, CI tests the supported versions, and RuboCop targets the oldest version's syntax.

Keep supporting older Ruby releases while doing so does not create meaningful maintenance work. Consider the versions users can install from operating-system packages; an upstream end-of-life date is context for that decision, not an automatic cutoff. [Ruby Core's maintenance-branch table](https://www.ruby-lang.org/en/downloads/branches/) records normal maintenance, security maintenance, and end-of-life status.

Contributors may suggest dropping a release when they can identify a concrete cost, such as a dependency no longer supporting it, compatibility code that complicates changes, or a CI burden that outweighs its user value. Explain the affected users and tradeoffs in the proposal. If the project accepts the change, make it in an intentional release, identify the last compatible Documark release in the release notes, and update the gemspec, CI matrix, RuboCop target, and documentation together.

## Frozen string literals

Begin every Ruby source file with:

```ruby
# frozen_string_literal: true
```

This makes string literals immutable by default. RuboCop's `Style/FrozenStringLiteralComment` cop enforces the comment.

## Hash keys

Use string keys for document data, layouts, configuration, options, and other application data passed between Documark components:

```ruby
options["target"] = "html"
title = data["title"]
```

Feature registry metadata also uses string keys, such as `metadata['plugin']` and `metadata['description']`.

Keep the key type consistent with an existing interface. Ruby keyword arguments and established internal APIs that use symbol keys, such as directive result hashes (`{ content: html, mode: :placeholder }`), retain their symbol keys. A string key and a symbol key are different keys; switching between them can break a caller.

RuboCop's `Style/StringHashKeys` cop is disabled because it pushes code toward symbol keys. The project-local `Documark/RequireStringHashKeys` cop reports symbol keys in hash literals and symbol-key hash access. For an intentional symbol-key API, add an inline `# rubocop:disable Documark/RequireStringHashKeys` with a reason.

## Quotation marks

Use single or double quotes according to readability. Choose the form that avoids unnecessary escaping; there is no required quote style. The `Style/StringLiterals` and `Style/StringLiteralsInInterpolation` cops are disabled for this reason.

## Changes and validation

Keep implementations simple and maintainable. When changing an interface, update its callers, fixtures, and tests to match the new behavior rather than retaining a broken compatibility path by default.

Run the relevant tests and inspect RuboCop results before committing:

```sh
bundle exec rake test
bundle exec rubocop
```

## Pull Requests

RuboCop runs as a separate pull request check, outside the test suite. If cops fail, it is necessary to resolve them, if following the recommendation doesn't improve code or is problematic or incorrect disable it with '# rubocop:disable-next <copname>', or at the beginning of file with '# rubocop:disable' after string_literals. A suggestion to globally disable a rubocop rule should be opened as an issue.
