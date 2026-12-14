---
name: react-native
description: React Native mobile app with Expo and TypeScript, supporting iOS and Android from a single codebase.
when-to-use: User wants to scaffold a React Native mobile app with Expo and TypeScript for iOS and Android.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Mobile
icon: iphone
estimated-minutes: 3
tags: [react-native, expo, typescript, mobile]
suggested-open-file: App.tsx
prerequisites:
  - name: Node.js
    check-command: node --version
    version-regex: v(\d+\.\d+\.\d+)
    min-version: 18.0.0
    install-hint: brew install node
    install-command: brew install node
    docs-url: https://nodejs.org
    optional: false
version-check:
  package: expo
  registry: npm
  last-known-version: 52.0.0
  last-updated: 2026-03-21
---

# React Native (Expo) project scaffolder

Scaffold a React Native app using Expo with TypeScript. Use `npx create-expo-app` with the `blank-typescript` template to create the project. The generated project should include:

- `package.json` with Expo SDK 52+ and TypeScript dependencies
- `tsconfig.json` extending `expo/tsconfig.base`
- `app.json` with Expo configuration
- `App.tsx` with a starter screen using `View`, `Text`, and `StyleSheet`
- `.gitignore` for Expo/React Native projects

After scaffolding, verify the project is valid by running `npx expo doctor`. The template handles all configuration — do not manually create config files that `create-expo-app` already provides. The app should be ready to run with `npx expo start`.

## Agent notes

`create-expo-app` handles all scaffolding including dependency installation. The `--template blank-typescript` flag creates a minimal TypeScript project. Expo SDK 52 uses React Native 0.76+ with the new architecture enabled by default. To run on iOS simulator: `npx expo run:ios`. To run on Android emulator: `npx expo run:android`. The Expo Go app can also be used for quick testing via `npx expo start`.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
