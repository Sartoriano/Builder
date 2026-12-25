#!/bin/sh
# Stands in for ssh during tests: runs the Git command on local folders instead of on a server.
for last; do :; done
cd "$BUILDER_TEST_STATE/remotes" && eval "$last"
