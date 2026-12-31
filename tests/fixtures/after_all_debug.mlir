// -----// IR Dump After BufferResultsToOutParams (buffer-results-to-out-params) ('builtin.module' operation) //----- //
#map = affine_map<(d0, d1) -> (d0, d1)>
#loc1 = loc("/workspace/model.mlir":7:3)
#loc2 = loc("/workspace/model.mlir":8:10)
module {
  func.func @kernel(%arg0: memref<1x128xf32> loc("/workspace/model.mlir":7:19), %arg1: memref<1x128xf32> loc("/workspace/model.mlir":7:3)) {
    linalg.generic {indexing_maps = [#map, #map], iterator_types = ["parallel", "parallel"]} ins(%arg0 : memref<1x128xf32>) outs(%arg1 : memref<1x128xf32>) {
    ^bb0(%in: f32 loc("/workspace/model.mlir":8:10), %out: f32 loc("/workspace/model.mlir":8:10)):
      %0 = math.exp %in : f32 loc(#loc2)
      linalg.yield %0 : f32 loc(#loc2)
    } loc(#loc2)
    return loc(#loc1)
  } loc(#loc1)
} loc(#loc)
#loc = loc("/workspace/model.mlir":1:1)

// -----// IR Dump After ConvertLinalgToAffineLoops (convert-linalg-to-affine-loops) ('builtin.module' operation) //----- //
#loc1 = loc("/workspace/model.mlir":7:3)
#loc4 = loc("/workspace/model.mlir":8:10)
module {
  func.func @kernel(%arg0: memref<1x128xf32> loc("/workspace/model.mlir":7:19), %arg1: memref<1x128xf32> loc("/workspace/model.mlir":7:3)) {
    affine.for %arg2 loc("/workspace/model.mlir":8:10) = 0 to 1 {
      affine.for %arg3 loc("/workspace/model.mlir":8:10) = 0 to 128 {
        %0 = affine.load %arg0[%arg2, %arg3] : memref<1x128xf32> loc(#loc4)
        %1 = math.exp %0 : f32 loc(#loc4)
        affine.store %1, %arg1[%arg2, %arg3] : memref<1x128xf32> loc(#loc4)
      } loc(#loc4)
    } loc(#loc4)
    return loc(#loc1)
  } loc(#loc1)
} loc(#loc)
#loc = loc("/workspace/model.mlir":1:1)
#loc3 = loc(unknown)
