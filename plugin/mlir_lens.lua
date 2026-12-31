if vim.g.loaded_mlir_lens then
  return
end
vim.g.loaded_mlir_lens = true

local cmd = vim.api.nvim_create_user_command

cmd("MlirLens", function(opts)
  require("mlir_lens").open(opts.args)
end, {
  nargs = "?",
  complete = "file",
  desc = "Open MLIR pass dump file, standalone .mlir, or --mlir-print-ir-tree-dir directory",
})

cmd("MlirLensClose", function()
  require("mlir_lens").actions.close()
end, { desc = "Close active MLIR Lens viewer tab" })

cmd("MlirLensReload", function()
  require("mlir_lens").actions.reload()
end, { desc = "Reload active MLIR dump from disk" })

cmd("MlirLensToggleSidebar", function()
  require("mlir_lens").actions.toggle_sidebar()
end, { desc = "Toggle visibility of the MLIR pass list sidebar" })

cmd("MlirLensToggleClean", function()
  require("mlir_lens").actions.toggle_clean()
end, { desc = "Toggle IR declutter (types, attrs, locs)" })

cmd("MlirLensCycleDiff", function()
  require("mlir_lens").actions.cycle_diff()
end, { desc = "Cycle diff mode (ssa / raw / off)" })

cmd("MlirLensSliceForward", function()
  require("mlir_lens").actions.slice_forward()
end, { desc = "Toggle forward (downward) SSA dataflow slice" })

cmd("MlirLensSliceBackward", function()
  require("mlir_lens").actions.slice_backward()
end, { desc = "Toggle backward (upward) SSA dataflow slice" })

cmd("MlirLensClearSlice", function()
  require("mlir_lens").actions.clear_slice()
end, { desc = "Clear active SSA dataflow slice" })

cmd("MlirLensGotoDef", function()
  require("mlir_lens").actions.goto_def()
end, { desc = "Go to SSA/symbol definition in scope" })

cmd("MlirLensPeek", function()
  require("mlir_lens").actions.peek_evolution()
end, { desc = "Open Before/After Op evolution popup" })
