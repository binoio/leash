#!/usr/bin/env zsh
set -euo pipefail

# Xcode Cloud post-clone hook: ensure AppIcon.icns exists before build/test.
cd "${CI_PRIMARY_REPOSITORY_PATH:-.}"
if [[ ! -f "Resources/AppIcon.icns" ]]; then
  swift Scripts/generate_icon.swift
fi
