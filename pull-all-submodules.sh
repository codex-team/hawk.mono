#!/bin/bash
echo "Updating all submodules from their configured remote branches..."
git submodule update --init --remote --recursive
