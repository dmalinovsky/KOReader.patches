local src = debug.getinfo(1, "S").source or ""
if src:sub(1, 1) == "@" then src = src:sub(2) end
local repo_root = src:match("^(.*)/tests/run_all%.lua$")
if not repo_root or repo_root == "" then
    repo_root = (src == "run_all.lua" or src == "./run_all.lua") and ".." or "."
end
package.path = repo_root .. "/?.lua;" .. repo_root .. "/tests/?.lua;" .. package.path

local test_lint = require("tests.test_lint")
local test_patches = require("tests.test_patches")
local test_soak = require("tests.test_soak")

local soak_cycles
if arg and arg[1] ~= nil then
    soak_cycles = tonumber(arg[1])
    if not soak_cycles or soak_cycles < 20 or math.floor(soak_cycles) ~= soak_cycles then
        error("Usage: luajit tests/run_all.lua [soak_cycles>=20]", 0)
    end
end

test_lint.run()
test_patches.run()
test_soak.run(soak_cycles)

print("ALL CHECKS PASSED")
