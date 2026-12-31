if vim.g.loaded_mlir_lens then
  return
end
vim.g.loaded_mlir_lens = true

vim.api.nvim_create_user_command("MlirLens", function(opts)
  require("mlir_lens").open(opts.args)
end, {
  nargs = "?",
  complete = "file",
  desc = "Open MLIR pass dump file, standalone .mlir, or --mlir-print-ir-tree-dir directory",
})

vim.api.nvim_create_user_command("MlirLensClose", function()
  require("mlir_lens").close()
end, {
  desc = "Close active MLIR Lens viewer tab",
})

vim.api.nvim_create_user_command("MlirLensReload", function()
  require("mlir_lens").reload()
end, {
  desc = "Reload active MLIR dump from disk",
})

vim.api.nvim_create_user_command("MlirLensToggleSidebar", function()
  require("mlir_lens").toggle_sidebar()
end, {
  desc = "Toggle visibility of the MLIR pass list sidebar",
})
