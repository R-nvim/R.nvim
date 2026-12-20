local assert = require("luassert")
local stub = require("luassert.stub")
local test_utils = require("./utils")

describe("LSP goto-definition", function()
    local definition_module
    local lsp_module
    local sent_messages = {}
    local send_msg_stub

    local function setup_test(content, cursor_pos)
        return test_utils.setup_lsp_test(content, cursor_pos)
    end

    local function get_last_message() return test_utils.get_last_message(sent_messages) end

    local function assert_null_response(req_id)
        local msg = get_last_message()
        assert.is_not_nil(msg, "No message was sent")
        assert.equals("N" .. req_id, msg.code)
    end

    local function assert_location_response(req_id, expected_line, expected_col)
        local msg = get_last_message()
        assert.is_not_nil(msg, "No message was sent")
        assert.equals("D", msg.code)
        assert.equals(req_id, msg.orig_id)
        if expected_line then assert.equals(expected_line, msg.line) end
        if expected_col then assert.equals(expected_col, msg.col) end
        return msg
    end

    before_each(function()
        sent_messages = {}
        package.loaded["r.lsp.definition"] = nil
        package.loaded["r.lsp.workspace"] = nil
        package.loaded["r.lsp"] = nil
        lsp_module = require("r.lsp")
        definition_module = require("r.lsp.definition")
        send_msg_stub = stub(
            lsp_module,
            "send_msg",
            function(params) table.insert(sent_messages, params) end
        )
        vim.g.R_Nvim_status = 0
    end)

    after_each(function()
        if send_msg_stub then send_msg_stub:revert() end
    end)

    describe("basic definitions", function()
        it("finds variable definition", function()
            setup_test("x <- 42\ny <- x", { 2, 5 })
            definition_module.goto_definition("req1")
            assert_location_response("req1", 0, 0)
        end)

        it("finds function definition", function()
            setup_test(
                "my_func <- function(a) { a + 1 }\nresult <- my_func(1)",
                { 2, 10 }
            )
            definition_module.goto_definition("req2")
            assert_location_response("req2", 0, 0)
        end)

        it("returns null when symbol not found", function()
            setup_test("x <- 42\nundefined_symbol", { 2, 0 })
            definition_module.goto_definition("req3")
            assert_null_response("req3")
        end)
    end)

    describe("embedded R", function()
        for _, ft in ipairs({ "quarto", "rmd" }) do
            it("resolves calls across " .. ft .. " chunks after edits", function()
                local buf = test_utils.create_r_buffer_from_string(
                    [[# Title
```{r setup}
  convert <- function(x) x
```
Some prose about `convert`.
```{python}
convert = 1
```
```{r}
convert(42)
```]],
                    ft
                )
                local parser = vim.treesitter.get_parser(buf, "markdown")
                definition_module.goto_definition("chunk", 9, 2, buf)
                assert_location_response("chunk", 2, 2)
                vim.api.nvim_buf_set_lines(buf, 2, 2, false, { "# inserted" })
                definition_module.goto_definition("edited", 10, 2, buf)
                assert_location_response("edited", 3, 2)
                assert.is_true(parser == vim.treesitter.get_parser(buf))
                vim.api.nvim_buf_delete(buf, { force = true })
            end)
        end

        it("reuses each document's R parser until its content changes", function()
            local ast = require("r.lsp.ast")
            local create = test_utils.create_r_buffer_from_string
            local a = create("```{r}\nx <- 1\n```", "quarto")
            local b = create("```{r}\nx <- 2\n```", "quarto")
            local first = ast.get_parser_and_root(a)
            local second = ast.get_parser_and_root(b)
            assert.is_not_nil(first)
            assert.is_not_nil(second)
            assert.is_true(first ~= second)
            assert.is_true(first == ast.get_parser_and_root(a))
            vim.api.nvim_buf_set_lines(a, 1, 2, false, { "x <- 3" })
            assert.is_true(first ~= ast.get_parser_and_root(a))
            assert.is_true(second == ast.get_parser_and_root(b))
            vim.api.nvim_buf_delete(a, { force = true })
            vim.api.nvim_buf_delete(b, { force = true })
        end)

        it("indexes unopened Quarto files without firing FileType", function()
            local events = {}
            local id = vim.api.nvim_create_autocmd("FileType", {
                callback = function(ev) table.insert(events, ev.match) end,
            })
            local defs =
                require("r.lsp.utils").parse_file_definitions("tests/fixtures/chunks.qmd")
            vim.api.nvim_del_autocmd(id)
            assert.same({}, events)
            assert.equals(8, defs.x[1].line)
            assert.equals(16, defs.y[1].line)
        end)
    end)

    describe("scope-aware resolution", function()
        it("finds parameter in function scope", function()
            setup_test("f <- function(param) {\n    result <- param + 1\n}", { 2, 14 })
            definition_module.goto_definition("req4")
            assert_location_response("req4", 0, 14)
        end)

        it("inner scope shadows outer", function()
            local content = [[
x <- 100
outer <- function() {
    x <- 200
    print(x)
}]]
            setup_test(content, { 4, 10 })
            definition_module.goto_definition("req5")
            assert_location_response("req5", 2, 4)
        end)

        it("searches outer scopes when not found in inner", function()
            local content = [[
x <- 100
f <- function(y) {
    z <- x + y
}]]
            setup_test(content, { 3, 9 })
            definition_module.goto_definition("req6")
            assert_location_response("req6", 0, 0)
        end)

        it("handles nested function definitions", function()
            local content = [[
outer <- function() {
    helper <- function(x) { x * 2 }
    result <- helper(10)
}]]
            setup_test(content, { 3, 14 })
            definition_module.goto_definition("req7")
            assert_location_response("req7", 1, 4)
        end)
    end)

    describe("targets pipeline", function()
        it("extracts tar_target symbol via find_in_current_buffer", function()
            local content = "tar_target(my_data, read.csv('file.csv'))"
            setup_test(content, { 1, 11 })
            local matches = definition_module.find_in_current_buffer("my_data")
            assert.equals(1, #matches)
            assert.equals(0, matches[1].line)
            assert.equals(11, matches[1].col)
        end)

        it("finds each tar_target in a typical pipeline list", function()
            local content = [[
list(
    tar_target(raw, get_data()),
    tar_target(clean, process(raw)),
    tar_target(result, analyze(clean))
)]]
            setup_test(content, { 1, 0 })
            local raw = definition_module.find_in_current_buffer("raw")
            assert.equals(1, #raw)
            assert.equals(1, raw[1].line)
            assert.equals(15, raw[1].col)

            local clean = definition_module.find_in_current_buffer("clean")
            assert.equals(1, #clean)
            assert.equals(2, clean[1].line)
            assert.equals(15, clean[1].col)

            local result = definition_module.find_in_current_buffer("result")
            assert.equals(1, #result)
            assert.equals(3, result[1].line)
            assert.equals(15, result[1].col)
        end)

        it("does not treat non-tar_target calls as target definitions", function()
            local content = "some_func(my_data, 42)"
            setup_test(content, { 1, 0 })
            local matches = definition_module.find_in_current_buffer("my_data")
            assert.equals(0, #matches)
        end)

        it("finds tar_file symbol", function()
            local content = "tar_file(report, generate_report(data))"
            setup_test(content, { 1, 0 })
            local matches = definition_module.find_in_current_buffer("report")
            assert.equals(1, #matches)
            assert.equals(0, matches[1].line)
            assert.equals(9, matches[1].col)
        end)

        it("jumps from target reference to tar_target definition", function()
            local content = "list(\n    tar_target(raw, get_data()),\n    tar_target(clean, process(raw)),\n    tar_target(result, analyze(clean))\n)\nprocess(raw)"
            setup_test(content, { 6, 9 })
            definition_module.goto_definition("req_targets_goto")
            assert_location_response("req_targets_goto", 1, 15)
        end)

        it("does not treat tar_read as a definition", function()
            local content = "tar_read(my_data)"
            setup_test(content, { 1, 0 })
            local matches = definition_module.find_in_current_buffer("my_data")
            assert.equals(0, #matches)
        end)
    end)

    describe("pipe chain column resolution", function()
        it("jumps to column definition in mutate from a reference", function()
            -- dir defined by mutate(dir = a), referenced in basename(dir)
            local content = "x |> mutate(dir = a) |> mutate(category = basename(dir))"
            -- cursor on `dir` in basename(dir): col=52
            setup_test(content, { 1, 52 })
            definition_module.goto_definition("req_pipe1")
            -- should jump to dir in mutate(dir = a) at col=12
            assert_location_response("req_pipe1", 0, 12)
        end)

        it("jumps to column definition from count() usage", function()
            local content = table.concat({
                "x |>",
                "  mutate(category = a) |>",
                "  count(category)",
            }, "\n")
            -- cursor on `category` in count(category): row=2, col=8
            setup_test(content, { 3, 8 })
            definition_module.goto_definition("req_pipe2")
            -- should jump to category in mutate(category = a) at row=1, col=9
            assert_location_response("req_pipe2", 1, 9)
        end)

        it("returns null for non-column argument names", function()
            local content = 'x |> dir_ls(glob = "*.png")'
            setup_test(content, { 1, 12 })
            definition_module.goto_definition("req_pipe3")
            assert_null_response("req_pipe3")
        end)
    end)

    describe("edge cases", function()
        it("handles empty buffer", function()
            setup_test("", { 1, 0 })
            definition_module.goto_definition("req8")
            assert_null_response("req8")
        end)

        it("handles symbols with dots and underscores", function()
            setup_test("my.var_name <- 100\nresult <- my.var_name", { 2, 10 })
            definition_module.goto_definition("req9")
            assert_location_response("req9", 0, 0)
        end)
    end)
end)
