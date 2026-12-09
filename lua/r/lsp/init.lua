local send_to_nvimcom = require("r.run").send_to_nvimcom

local warn = require("r.log").warn

local client_id

local qcell_opts = false

local config = require("r.config").get_config()
local options = config.r_ls or {}

local attach_list = {}

local M = {}

local ast = require("r.lsp.ast")

local get_piped_obj

---Find parent function's dataframe by using Treesitter to traverse the AST
---@param parent_fn string The parent function to look for (e.g., "ggplot")
---@param lnum integer Current line number (1-indexed)
---@return string | nil The dataframe name if found
local function find_ggplot_dataframe(parent_fn, lnum)
    local bufnr = vim.api.nvim_get_current_buf()

    local parser, _ = ast.get_parser_and_root(bufnr, "r")
    if not parser then return nil end

    local node = ast.node_at_position(bufnr, lnum - 1, 0)
    if not node then return nil end

    -- Walk up the tree to find the binary_operator chain (ggplot + layers)
    ---@type TSNode?
    local current = node
    while current do
        if current:type() == "binary_operator" then
            -- Found a + chain, search for the parent function using ast utility
            local call_node = ast.find_call_in_chain(bufnr, current, parent_fn)
            if call_node then
                -- Found the parent function, extract first argument using ast utility
                local firstobj = ast.get_first_call_argument(bufnr, call_node)
                if firstobj then return firstobj end

                -- Check for piped data before the call
                local call_start_row = call_node:start()
                local line = vim.api.nvim_buf_get_lines(
                    bufnr,
                    call_start_row,
                    call_start_row + 1,
                    true
                )[1]
                local pobj = get_piped_obj(line, call_start_row + 1)
                if pobj then return pobj end
            end
        end
        current = current:parent()
    end

    return nil
end

---Return object piped through either `|>` or `%>%`
---@param line string | nil
---@param lnum integer
---@return string | nil
get_piped_obj = function(line, lnum)
    local l
    l = vim.fn.getline(lnum - 1)
    if l then
        if l:find("|>%s*$") then return get_piped_obj(l, lnum - 1) end
        if l:find("%%>%%%s*$") then return get_piped_obj(l, lnum - 1) end
    end
    if line then
        if line:find("|>") then return line:match(".-([%w%._]+)%s*|>") end
        if line:find("%%>%%") then return line:match(".-([%w%._]+)%s*%%>%%") end
    end
    return nil
end

---Return first argument of function
---@param line string
---@param lnum integer
local get_first_obj = function(line, lnum)
    -- The function with the same name in r.cursor has a different purpose.
    -- r.cursor.get_first_obj: the cursor is expected to be over the function
    -- r.lsp.get_first_obj: the cursor is expected to be between the parentheses.
    local no
    local piece
    local funname
    local firstobj
    local pkg
    no = 0
    local op
    op = string.byte("(")
    local cp
    cp = string.byte(")")
    local idx
    local col1 = false
    repeat
        idx = #line
        while idx > 0 do
            if line:byte(idx) == op then
                no = no + 1
            elseif line:byte(idx) == cp then
                no = no - 1
            end
            if no == 1 then
                -- The opening parenthesis is here. Now, get the function and
                -- its first object (if in the same line)
                piece = string.sub(line, 1, idx - 1)
                funname = string.match(piece, ".-([%w%.:_]+)%s*$")
                if funname then pkg = string.match(piece, ".-([%w%._]+)::" .. funname) end
                piece = string.sub(line, idx + 1)
                firstobj = string.match(piece, "%s-([%w%.%_]+)")
                if funname then idx = string.find(line, funname) end
                break
            end
            idx = idx - 1
        end
        if funname then break end
        if line:find("^%S") then col1 = true end
        lnum = lnum - 1
        if lnum == 0 then break end
        line = vim.api.nvim_buf_get_lines(0, lnum - 1, lnum, true)[1]
    until col1
    return pkg, funname, firstobj, line, lnum, idx
end

---Check if we need to complete function arguments
---@param line string
---@param lnum integer
local need_R_args = function(line, lnum)
    local funname = nil
    local firstobj = nil
    local funname2 = nil
    local firstobj2 = nil
    local listdf = nil
    local nline = nil
    local nlnum = nil
    local cnum = nil
    local lib = nil
    lib, funname, firstobj, nline, nlnum, cnum = get_first_obj(line, lnum + 1)

    -- Save original nlnum for formula search (before fun_data_2 modifies it)
    local orig_nlnum = nlnum

    -- Check if this is a function for which we expect to complete data frame column names
    if funname then
        -- Check if the data.frame is supposed to be the first argument:
        for _, v in pairs(options.fun_data_1) do
            if v == funname then
                listdf = 1
                break
            end
        end

        -- Check if the data.frame is supposed to be the first argument of the
        -- nesting function:
        if not listdf and cnum > 1 then
            nline = string.sub(nline, 1, cnum - 1)
            for k, v in pairs(options.fun_data_2) do
                for _, a in pairs(v) do
                    if a == "*" or funname == a then
                        _, funname2, firstobj2, nline, nlnum, _ =
                            get_first_obj(nline, nlnum)
                        if funname2 == k then
                            firstobj = firstobj2
                            listdf = 2
                            break
                        end
                    end
                end
            end
        end

        -- Check for formula functions (facet_wrap, facet_grid, vars, etc.)
        -- These functions take column names as arguments, so complete from parent ggplot's data
        if not listdf and options.fun_data_formula then
            for parent_fn, formula_fns in pairs(options.fun_data_formula) do
                for _, fn in pairs(formula_fns) do
                    if fn == funname then
                        -- Found matching function, now find parent's dataframe
                        local df = find_ggplot_dataframe(parent_fn, orig_nlnum)
                        if df then
                            firstobj = df
                            listdf = 3
                        end
                        break
                    end
                end
                if listdf then break end
            end
        end
    end

    -- Check if the first object was piped
    local pobj = get_piped_obj(nline, nlnum)
    if pobj then firstobj = pobj end
    local resp
    resp = {
        lib = lib,
        fnm = funname,
        fnm2 = funname2,
        firstobj = firstobj,
        listdf = listdf,
        firstobj2 = firstobj2,
        pobj = pobj,
    }
    return resp
end

--- Get language at current cursor position in a Quarto document
---@param lines string[]
---@param lnum integer
---@return string
local get_quarto_lang = function(lines, lnum)
    if config.register_treesitter then
        return require("r.utils").get_lang()
    else
        for i = lnum, 1, -1 do
            if string.find(lines[i], "^```{%s*r") then
                return "r"
            elseif string.find(lines[i], "^%s*```") then
                break
            end
        end
    end
    return "other"
end

--- Get language at current cursor position in an Rnoweb document
---@param lines string[]
---@param lnum integer
---@return string
local get_rnoweb_lang = function(lnum, lines)
    for i = lnum, 1, -1 do
        if string.find(lines[i], "^%s*<<.*>>=") then
            return "r"
        elseif string.find(lines[i], "^@") then
            return "other"
        end
    end
    return "other"
end

--- Get language at current cursor position in an Rhelp document
---@param lines string[]
---@param lnum integer
---@return string
local get_rhelp_lang = function(lnum, lines)
    for i = lnum, 1, -1 do
        if string.find(lines[i], [[\%S+{]]) then
            if
                string.find(lines[i], [[\examples{]])
                or string.find(lines[i], [[\usage{]])
            then
                return "r"
            end
            break
        end
    end
    return "other"
end

--- Get language at current cursor position
---@param lnum integer
---@return string
local get_lang = function(lnum)
    local lines = vim.api.nvim_buf_get_lines(0, 0, lnum, true)
    if vim.bo.filetype == "rmd" or vim.bo.filetype == "quarto" then
        return get_quarto_lang(lines, lnum)
    elseif vim.bo.filetype == "typst" then
        return get_quarto_lang(lines, lnum)
    elseif vim.bo.filetype == "rnoweb" then
        return get_rnoweb_lang(lnum, lines)
    elseif vim.bo.filetype == "rhelp" then
        return get_rhelp_lang(lnum, lines)
    end
    return "other"
end

--- Get the word before the cursor, considering that Unicode
--- characters use more bytes than occupy display cells
---@param line string Current line
---@param cnum integer Cursor position (LSP: UTF-16 code units, same as characters for BMP)
---@param pttrn? string Pattern to get word for completion
local get_word = function(line, cnum, pttrn)
    local byte_idx = vim.fn.byteidx(line, cnum)
    if byte_idx < 0 then byte_idx = #line end
    local preline = line:sub(1, byte_idx)
    local pattern = pttrn and pttrn
        or "([%a\192-\244\128-\191_.][%w_.:@$\192-\244\128-\191]*)$"
    local wrd = preline:match(pattern)
    return wrd
end

---Identify what should be completed and send request back to rnvimserver
---@param req_id string
---@param lnum integer
---@param cnum integer
function M.complete(req_id, lnum, cnum)
    local cline = vim.api.nvim_buf_get_lines(0, lnum, lnum + 1, true)[1]

    local wrd = get_word(cline, cnum)

    -- Symbols defined in the buffer that are visible at the cursor (function
    -- parameters, local variables, ...), as "name:kind name:kind ...". These
    -- do not exist in .GlobalEnv, so rnvimserver can't know them otherwise.
    -- The kind of symbols defined at file level (outside any function) gets
    -- a "g" suffix: they may be the same object as in .GlobalEnv.
    ---@param base string?
    ---@return string?
    local get_locals = function(base)
        if not base or vim.bo.filetype ~= "r" then return nil end
        local byte_col = vim.fn.byteidx(cline, cnum)
        if byte_col < 0 then byte_col = #cline end
        local ok, syms =
            pcall(require("r.lsp.scope").list_visible_symbols, 0, lnum, byte_col, base)
        if not ok or #syms == 0 then return nil end
        local parts = {}
        for _, s in ipairs(syms) do
            -- Only syntactic names: they can't contain ':', ' ' or quotes
            if s.name:match("^[%w_.\128-\255]+$") then
                table.insert(
                    parts,
                    s.name .. ":" .. s.kind .. (s.file_level and "g" or "")
                )
            end
        end
        if #parts == 0 then return nil end
        return table.concat(parts, " ")
    end

    -- Send a completion request to rnvimserver, adding the local symbols
    local send_cmp_msg = function(msg)
        msg.locals = get_locals(msg.base)
        M.send_msg(msg)
    end

    local in_roxygen_examples = false
    if
        vim.bo.filetype == "r"
        and config.roxygen_hl
        and cline:find("^%s*#'%s")
        and cnum > 2
    then
        local c_pos = wrd and cnum - #wrd or cnum
        local c_char = cline:sub(c_pos, c_pos)
        local cmp_type = "none"
        if c_char == "\\" then
            cmp_type = "CH"
        elseif c_char == "@" then
            cmp_type = "CO"
        end
        if cmp_type == "none" then
            local rotag_lnum = vim.fn.search("^#' @", "bnW")
            if rotag_lnum == 0 then
                M.send_msg({ code = "E" .. req_id })
                return
            end
            local rotag_line =
                vim.api.nvim_buf_get_lines(0, rotag_lnum - 1, rotag_lnum, true)[1]
            if
                rotag_line
                and rotag_line:find("^#' @examples")
                and not cline:sub(1, cnum):find("^#' .*#")
            then
                in_roxygen_examples = true
            else
                M.send_msg({ code = "E" .. req_id })
                return
            end
        else
            if wrd then
                M.send_msg({ code = cmp_type, orig_id = req_id, base = wrd })
            else
                M.send_msg({ code = cmp_type, orig_id = req_id })
            end
            return
        end
    end

    -- Check if this is Rmd and the cursor is in the chunk header
    if vim.bo.filetype == "rmd" and cline:find("^```{r") then
        if wrd then
            M.send_msg({ code = "CC", orig_id = req_id, base = wrd })
        else
            M.send_msg({ code = "CC", orig_id = req_id })
        end
        return
    end

    -- Check if the cursor is in R code
    local lang = "r"
    if vim.bo.filetype ~= "r" then
        lang = get_lang(lnum)
        if vim.bo.filetype == "rmd" or vim.bo.filetype == "quarto" then
            if lang == "markdown_inline" then
                local wrd2 = get_word(cline, cnum, "(@[tf]%S*)")
                if wrd2 and wrd2:find("^@[tf]%S*") then
                    local lbls = require("r.lsp.figtbl").get_labels(wrd2)
                    if #lbls > 0 then
                        M.send_msg({ code = "C@", orig_id = req_id, items = lbls })
                        return
                    end
                end
                M.send_msg({ code = "E" .. req_id })
                return
            end
        elseif vim.bo.filetype == "rnoweb" and lang ~= "r" then
            M.send_msg({ code = "E" .. req_id })
            return
        elseif vim.bo.filetype == "rhelp" then
            if lang ~= "r" then
                local c_pos = wrd and cnum - #wrd or cnum
                if cline:sub(c_pos, c_pos) == "\\" then
                    if wrd then
                        M.send_msg({ code = "CH", orig_id = req_id, base = wrd })
                    else
                        M.send_msg({ code = "CH", orig_id = req_id })
                    end
                else
                    M.send_msg({ code = "E" .. req_id })
                end
                return
            end
        end
    end

    -- Is the current cursor position within the YAML header of an R or Python block of code?
    if (lang == "r" or lang == "python") and cline:find("^#| ") then
        if cline:find("^#| .*:") and not cline:find("^#| .*: !expr ") then
            M.send_msg({ code = "E" .. req_id })
            return
        end
        if not cline:find("^#| .*: !expr ") then
            if not qcell_opts then
                qcell_opts = require("r.lsp.quarto").get_cell_opts(options.quarto_intel)
            end
            if wrd then
                M.send_msg({ code = "CB", orig_id = req_id, base = wrd })
            else
                M.send_msg({ code = "CB", orig_id = req_id })
            end
            return
        end
    end

    if lang ~= "r" then
        M.send_msg({ code = "E" .. req_id })
        return
    end

    -- check if the cursor is within comment or string
    local snm = ""
    local c = vim.treesitter.get_captures_at_pos(0, lnum, cnum - 1)
    if #c > 0 then
        for _, v in pairs(c) do
            if v.capture == "string" then
                snm = "rString"
            elseif v.capture == "comment" and not in_roxygen_examples then
                M.send_msg({ code = "E" .. req_id })
                return
            end
        end
    elseif vim.bo.filetype == "rhelp" then
        -- We still need to call synIDattr because there is no treesitter parser for rhelp
        snm = vim.fn.synIDattr(vim.fn.synID(lnum, cnum - 1, 1), "name")
        if snm == "rComment" then
            M.send_msg({ code = "E" .. req_id })
            return
        end
    end

    -- Should we complete function arguments?
    local nra
    nra = need_R_args(cline:sub(1, cnum), lnum)

    if nra.fnm then
        -- We are passing arguments for a function.

        -- Special completion for library and require
        if
            (nra.fnm == "library" or nra.fnm == "require")
            and (not nra.firstobj or nra.firstobj == wrd)
        then
            M.send_msg({ code = "5", orig_id = req_id, base = wrd, fnm = "#" })
            return
        end

        if snm == "rString" then
            M.send_msg({ code = "E" .. req_id })
            return
        end

        if nra.firstobj == nil then
            -- Get the arguments of the first function whose name matches nra.fnm
            if nra.lib then
                send_cmp_msg({
                    code = "5",
                    orig_id = req_id,
                    base = wrd,
                    fnm = nra.lib .. "::" .. nra.fnm,
                })
            else
                send_cmp_msg({ code = "5", orig_id = req_id, base = wrd, fnm = nra.fnm })
            end
            return
        else
            if vim.g.R_Nvim_status == 7 then
                -- Request method according to class of first object
                local msg
                msg = string.format(
                    "nvimcom:::get_method('%s', '%s', '%s'",
                    req_id,
                    nra.fnm,
                    nra.firstobj
                )
                if wrd then msg = msg .. ", '" .. wrd .. "'" end
                if nra.lib then msg = msg .. ", lib = '" .. nra.lib .. "'" end
                if nra.listdf then
                    if nra.listdf == 1 or nra.listdf == 3 then
                        msg = msg .. ", df = '" .. nra.firstobj .. "'"
                    elseif nra.listdf == 2 then
                        if nra.firstobj2 then
                            msg = msg .. ", df = '" .. nra.firstobj2 .. "'"
                        elseif nra.firstobj then
                            msg = msg .. ", df = '" .. nra.firstobj .. "'"
                        end
                    end
                end
                local locals = get_locals(wrd)
                if locals then msg = msg .. ", locals = '" .. locals .. "'" end
                msg = msg .. ")"
                send_to_nvimcom("E", msg)
            else
                if nra.listdf then
                    local df_name
                    if nra.listdf == 1 or nra.listdf == 3 then
                        df_name = nra.firstobj
                    else
                        df_name = nra.firstobj2 or nra.firstobj
                    end
                    send_cmp_msg({
                        code = "5",
                        orig_id = req_id,
                        base = wrd,
                        fnm = nra.fnm,
                        df = df_name,
                    })
                else
                    send_cmp_msg({
                        code = "5",
                        orig_id = req_id,
                        base = wrd,
                        fnm = nra.fnm,
                    })
                end
            end
            return
        end
    end

    if snm == "rString" then
        M.send_msg({ code = "E" .. req_id })
        return
    end

    if not wrd then
        M.send_msg({ code = "E" .. req_id })
        return
    end

    send_cmp_msg({ code = "5", orig_id = req_id, base = wrd })
end

--- Get function name according to cursor position
---@return table | nil
local get_function_name = function()
    local cpos = vim.api.nvim_win_get_cursor(0)
    if not cpos then return nil end
    local cnum = cpos[2]
    local lnum = cpos[1] - 1
    local cline = vim.api.nvim_buf_get_lines(0, lnum, lnum + 1, true)[1]
    local nra = need_R_args(cline:sub(1, cnum), lnum)
    return nra
end

---Identify what object should have its details displayed on hover
---@param req_id string
M.hover = function(req_id)
    local word = require("r.cursor").get_keyword()

    if word == "" or require("r.utils").get_lang() ~= "r" then
        M.send_msg({ code = "N" .. req_id })
        return
    end

    local msg = { code = "H", orig_id = req_id, word = word }

    local bufnr = vim.api.nvim_get_current_buf()
    local cursor = vim.api.nvim_win_get_cursor(0)
    if not cursor then
        M.send_msg({ code = "N" .. req_id })
        return
    end
    local row, col = cursor[1] - 1, cursor[2]

    local ok, captures = pcall(vim.treesitter.get_captures_at_pos, bufnr, row, col)
    if ok and captures then
        for _, capture in ipairs(captures) do
            if capture.capture == "function.call" then
                local first_obj = require("r.cursor").get_first_obj()
                if first_obj ~= "" then msg.fobj = first_obj end
                break
            end
        end
    end

    M.send_msg(msg)
end

---Identify what function should have its signature displayed on a float window
---@param req_id string
M.signature = function(req_id)
    if vim.bo.filetype ~= "r" then
        local cpos = vim.api.nvim_win_get_cursor(0)
        if not cpos then return end
        local lnum = cpos[1] - 1
        local lang = get_lang(lnum)
        if lang ~= "r" then return end
    end

    local nra = get_function_name()
    if nra and nra.fnm then
        -- triggered by `(`
        M.send_msg({ code = "S", orig_id = req_id, word = nra.fnm, fobj = nra.firstobj })
    else
        -- triggered manually
        local word = require("r.cursor").get_keyword()
        if word and word ~= ")" then
            M.send_msg({ code = "S", orig_id = req_id, word = word })
        else
            M.send_msg({ code = "N" .. req_id })
        end
    end
end

local r_filetypes =
    { r = true, rmd = true, quarto = true, rnoweb = true, rhelp = true, typst = true }

--- Return the source R buffer for an LSP request.
--- Prefers the bufnr passed from C (via vim.uri_to_bufnr). Falls back to
--- searching buffers attached to the r_ls client.
---@param bufnr? integer
---@return integer
local function get_r_bufnr(bufnr)
    if
        bufnr
        and bufnr > 0
        and vim.api.nvim_buf_is_valid(bufnr)
        and r_filetypes[vim.bo[bufnr].filetype]
    then
        return bufnr
    end
    if client_id then
        local client = vim.lsp.get_client_by_id(client_id)
        if client then
            for b in pairs(client.attached_buffers) do
                if r_filetypes[vim.bo[b].filetype] then return b end
            end
        end
    end
    return vim.api.nvim_get_current_buf()
end

---Go to definition of the symbol under cursor
---@param req_id string
---@param line integer LSP line (0-indexed)
---@param col integer LSP character (0-indexed)
---@param bufnr integer Source buffer (resolved from textDocument URI)
M.definition = function(req_id, line, col, bufnr)
    bufnr = get_r_bufnr(bufnr)
    -- Check if we're in R code for non-R filetypes
    if vim.bo[bufnr].filetype ~= "r" then
        local lang = "other"
        vim.api.nvim_buf_call(bufnr, function() lang = get_lang(line) end)
        if lang ~= "r" then
            M.send_msg({ code = "N" .. req_id })
            return
        end
    end

    -- Delegate to the definition module
    require("r.lsp.definition").goto_definition(req_id, line, col, bufnr)
end

---Find workspace symbols matching a query
---@param req_id string
---@param query string
M.workspace_symbols = function(req_id, query)
    require("r.lsp.symbols").workspace_symbols(req_id, query)
end

---Get document symbols for the current buffer
---@param req_id string
M.document_symbols = function(req_id)
    -- Check if we're in R code for non-R filetypes
    if vim.bo.filetype ~= "r" then
        local cpos = vim.api.nvim_win_get_cursor(0)
        if not cpos then
            M.send_msg({ code = "N" .. req_id })
            return
        end
        local lnum = cpos[1] - 1
        local lang = get_lang(lnum)
        if lang ~= "r" then
            M.send_msg({ code = "N" .. req_id })
            return
        end
    end

    require("r.lsp.symbols").document_symbols(req_id)
end

---Find all references to the symbol under cursor
---@param req_id string
---@param line integer LSP line (0-indexed)
---@param col integer LSP character (0-indexed)
---@param bufnr integer Source buffer (resolved from textDocument URI)
M.references = function(req_id, line, col, bufnr)
    bufnr = get_r_bufnr(bufnr)
    -- Check if we're in R code for non-R filetypes
    if vim.bo[bufnr].filetype ~= "r" then
        local lang = "other"
        vim.api.nvim_buf_call(bufnr, function() lang = get_lang(line) end)
        if lang ~= "r" then
            M.send_msg({ code = "N" .. req_id })
            return
        end
    end

    require("r.lsp.references").find_references(req_id, line, col, bufnr)
end

---Rename all references to the symbol under cursor
---@param req_id string
---@param line integer LSP line (0-indexed)
---@param col integer LSP character (0-indexed)
---@param bufnr integer Source buffer (resolved from textDocument URI)
---@param new_name string Replacement identifier
M.rename = function(req_id, line, col, bufnr, new_name)
    bufnr = get_r_bufnr(bufnr)
    if vim.bo[bufnr].filetype ~= "r" then
        local lang = "other"
        vim.api.nvim_buf_call(bufnr, function() lang = get_lang(line) end)
        if lang ~= "r" then
            M.send_msg({ code = "N" .. req_id })
            return
        end
    end
    require("r.lsp.rename").rename_symbol(req_id, line, col, bufnr, new_name)
end

---Find implementations of the symbol under cursor
---@param req_id string
---@param line integer LSP line (0-indexed)
---@param col integer LSP character (0-indexed)
---@param bufnr integer Source buffer (resolved from textDocument URI)
M.implementation = function(req_id, line, col, bufnr)
    bufnr = get_r_bufnr(bufnr)
    -- Check if we're in R code for non-R filetypes
    if vim.bo[bufnr].filetype ~= "r" then
        local lang = "other"
        vim.api.nvim_buf_call(bufnr, function() lang = get_lang(line) end)
        if lang ~= "r" then
            M.send_msg({ code = "N" .. req_id })
            return
        end
    end

    local word = require("r.lsp.utils").get_word_at_bufpos(bufnr, line, col)
    if word then require("r.lsp.implementation").find_implementations(req_id, word) end
end

---Find all highlights for the symbol under cursor (current buffer only)
---@param req_id string
---@param line integer LSP line (0-indexed)
---@param col integer LSP character (0-indexed)
---@param bufnr integer Source buffer (resolved from textDocument URI)
M.document_highlight = function(req_id, line, col, bufnr)
    bufnr = get_r_bufnr(bufnr)
    if vim.bo[bufnr].filetype ~= "r" then
        local lang = "other"
        vim.api.nvim_buf_call(bufnr, function() lang = get_lang(line) end)
        if lang ~= "r" then
            M.send_msg({ code = "N" .. req_id })
            return
        end
    end
    require("r.lsp.highlight").document_highlight(req_id, line, col, bufnr)
end

--- Execute lua command sent by rnvimserver
local function exe_cmd(_, result, _)
    local res = result.command
    vim.schedule(function()
        local f = loadstring(res)
        if f then f() end
    end)
end

--- Callback invoked on client exit.
---@param code integer Exit code of the process
---@param signal integer Number describing the signal used to terminate (if any)
---@param client integer Client handle
local function on_exit(code, signal, client)
    local cfg = require("r.config").get_config()
    if vim.g.R_Nvim_status == 7 and cfg.auto_quit then
        vim.g.R_nvim_auto_quit_pending = true
    end

    vim.g.R_Nvim_status = 1
    if code == 0 then return end
    local msg = string.format("r_ls exit (%d, %d, %d)", code, signal, client)
    vim.schedule(function() vim.notify(msg) end)
end

--- Callback invoked when the client operation prints to stderr
--- @param code number Number describing the error. See vim.lsp.rpc.client_errors
--- @param err string Error message
local function on_error(code, err)
    local msg = string.format("r_ls error (%d):\n%s", code, err)
    vim.schedule(function() vim.notify(msg) end)
end

local attach_to_all = function()
    for _, v in pairs(attach_list) do
        if v.attach then
            if not vim.lsp.buf_is_attached(v.bufnr, client_id) then
                vim.lsp.buf_attach_client(v.bufnr, client_id)
            end
            v.attach = false
        end
    end
end

--- Attach the language server to the specified buffer
---@param bufnr integer
M.attach_to_buffer = function(bufnr)
    attach_list[tostring(bufnr)] = { bufnr = bufnr, attach = true }
    if client_id then attach_to_all() end
end

--- Start rnvimserver
---@param rns_env table Environment variables
function M.start(rns_env)
    vim.lsp.config("r_ls", {})
    require("r.lsp.workspace").setup()

    vim.api.nvim_create_user_command(
        "RRebuildIndex",
        function() require("r.lsp.workspace").rebuild_index() end,
        { desc = "Rebuild R workspace definition index" }
    )

    client_id = vim.lsp.start({
        name = "r_ls",
        cmd = { "rnvimserver" },
        -- cmd = {
        --     "valgrind",
        --     "--leak-check=full",
        --     "--log-file=/tmp/rnvimserver_valgrind_log",
        --     "rnvimserver",
        -- },
        cmd_env = rns_env,
        on_exit = on_exit,
        on_error = on_error,
        handlers = {
            ["client/exeRnvimCmd"] = exe_cmd,
        },
    })
    attach_to_all()
end

---Send a custom notification to rnvimserver
---@param params table A valid json LSP params
function M.send_msg(params)
    local buf = require("r.edit").get_rscript_buf()
    -- lua_ls will warn that "exeRnvimCmd" is not a valid method
    local res = vim.lsp.buf_notify(buf, "exeRnvimCmd", params)
    if not res then warn("Failed to send message to r_ls: " .. vim.inspect(params)) end
end

return M
