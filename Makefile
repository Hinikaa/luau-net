.PHONY: test test-lua51 test-luajit

test: test-lua51 test-luajit

test-lua51:
	lua5.1 test.lua

test-luajit:
	luajit test.lua
