---
name: php-scripting
short: Write PHP, Laravel, Pest, and PHPUnit code with project-local conventions and focused verification.
description: PHP project guidance for Composer, Laravel models/factories, Pest/PHPUnit tests, unique Pest descriptions, and focused test commands.
when-to-use: The repository contains PHP source, composer.json, Laravel app files, Pest tests, PHPUnit tests, or artisan commands.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# PHP scripting

Use the repository's PHP framework and test runner as the authority. Composer,
Laravel, Pest, and PHPUnit projects encode important conventions in neighboring
tests, factories, base test classes, `tests/Pest.php`, and `composer.json`.

## Layout and imports

- Match neighboring file layout and namespaces. Laravel application code usually
  lives under `app/`, tests under `tests/Feature` or `tests/Unit`, and factories
  under `database/factories`.
- Keep imports at the top of the file after `<?php` and any
  `declare(strict_types=1);` line. Do not add a second `use` block later in a
  Pest file.
- For model work, inspect the model's casts, fillable fields, relationships, and
  factories before choosing assertions. Compare enum-cast attributes to enum
  cases when the model casts them, and to stored strings only when the model does
  not cast them.

## Pest and PHPUnit tests

- In Pest, every `it('...')` or `test('...')` description in the same file must
  be unique. `Pest\Exceptions\TestAlreadyExist` means you duplicated a test
  description; open the file and consolidate, rename, or delete the duplicate
  block instead of editing imports or re-running blindly.
- In Pest, check `tests/Pest.php` and sibling tests before adding
  `uses(TestCase::class)` to a new file. Many Laravel projects bind
  `Tests\TestCase` once per folder there; if so, do not repeat the local
  `use Tests\TestCase;` / `uses(TestCase::class);` pair in the test file.
- Follow the existing style: Pest closures and `expect(...)` chains for Pest
  files; PHPUnit `TestCase` methods for PHPUnit files. Do not mix styles unless
  neighboring tests already do.
- Start from sibling tests and shared setup. Reuse existing factories,
  `RefreshDatabase`, helper traits, base test classes, and relationship patterns.
- For test-authoring tasks, write behavior-sensitive tests for the behavior the
  repository actually implements. Do not add migrations, models, or product code
  just to make a requested checklist phrase testable.
- Avoid duplicating the same behavior twice under slightly different wording. One
  focused test per required behavior is better than a large overlapping file that
  is hard to repair.

## Verification

- If `vendor/` is missing, run `composer install` before the test command.
- Prefer focused verification while iterating: `vendor/bin/pest path/to/Test.php`
  or `vendor/bin/phpunit --filter TestName`, matching the project runner.
- Read the first runner diagnostic and repair that exact failure. Syntax/import
  errors, duplicate Pest descriptions, missing factories, and failed assertions
  call for different repairs.
