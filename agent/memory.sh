#!/usr/bin/env bash
# Nebula Memory (stub - Phase 4)
memory_save() { echo "$1=$2" >> "$HOME/.nebula/memory.txt" 2>/dev/null; }
memory_get()  { grep "^$1=" "$HOME/.nebula/memory.txt" 2>/dev/null | cut -d= -f2-; }
memory_clear(){ rm -f "$HOME/.nebula/memory.txt"; }
