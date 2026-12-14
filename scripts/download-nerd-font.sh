#!/bin/bash
# Downloads JetBrains Mono Nerd Font for terminal powerline/devicon glyph support.
# Run from project root: ./scripts/download-nerd-font.sh

set -euo pipefail

FONT_DIR="Sources/BurinApp/Resources/Fonts"
mkdir -p "$FONT_DIR"

echo "Downloading JetBrains Mono Nerd Font..."
curl -L -o /tmp/JetBrainsMono.tar.xz "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.tar.xz"

echo "Extracting..."
cd /tmp && tar xf JetBrainsMono.tar.xz

cd - > /dev/null
cp /tmp/JetBrainsMonoNerdFontMono-Regular.ttf "$FONT_DIR/"
cp /tmp/JetBrainsMonoNerdFontMono-Bold.ttf "$FONT_DIR/"
cp /tmp/JetBrainsMonoNerdFontMono-Italic.ttf "$FONT_DIR/"
cp /tmp/OFL.txt "$FONT_DIR/"

echo "Done! Font files installed to $FONT_DIR/"
echo "  - JetBrainsMonoNerdFontMono-Regular.ttf"
echo "  - JetBrainsMonoNerdFontMono-Bold.ttf"
echo "  - JetBrainsMonoNerdFontMono-Italic.ttf"
echo "  - OFL.txt (SIL Open Font License)"
