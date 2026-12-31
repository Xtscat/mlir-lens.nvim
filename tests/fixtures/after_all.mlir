// -----// IR Dump After ApplyDistributeTransform (apply-distribute-transform) ('builtin.module' operation: @Demo) //----- //
module @Demo {
  func.func @main(%arg0: tensor<2x128xf32>) -> tensor<2x128xf32> attributes {dp_attr = #demo.dp<DP = 2 : 0, 1>, host_func} {
    %0:2 = "demo.buffer_cast"(%arg0) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<2x128xf32>) -> (tensor<1x128xf32>, tensor<1x128xf32>)
    %1 = "demo.softmax"(%0#0) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %2 = "demo.softmax"(%0#1) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %3 = "demo.buffer_cast"(%1, %2) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<1x128xf32>, tensor<1x128xf32>) -> tensor<2x128xf32>
    %4:2 = "demo.buffer_cast"(%3) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<2x128xf32>) -> (tensor<1x128xf32>, tensor<1x128xf32>)
    %5 = "demo.softmax"(%4#0) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %6 = "demo.softmax"(%4#1) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %7 = "demo.buffer_cast"(%5, %6) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<1x128xf32>, tensor<1x128xf32>) -> tensor<2x128xf32>
    return %7 : tensor<2x128xf32>
  }
}

// -----// IR Dump After Canonicalizer (canonicalize) ('builtin.module' operation: @Demo) //----- //
module @Demo {
  func.func @main(%arg0: tensor<2x128xf32>) -> tensor<2x128xf32> attributes {dp_attr = #demo.dp<DP = 2 : 0, 1>, host_func} {
    %0:2 = "demo.buffer_cast"(%arg0) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<2x128xf32>) -> (tensor<1x128xf32>, tensor<1x128xf32>)
    %1 = "demo.softmax"(%0#0) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %2 = "demo.softmax"(%0#1) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %3 = "demo.softmax"(%1) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %4 = "demo.softmax"(%2) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %5 = "demo.buffer_cast"(%3, %4) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<1x128xf32>, tensor<1x128xf32>) -> tensor<2x128xf32>
    return %5 : tensor<2x128xf32>
  }
}

// -----// IR Dump After NoOpPass (no-op-pass) ('builtin.module' operation: @Demo) //----- //
module @Demo {
  func.func @main(%arg0: tensor<2x128xf32>) -> tensor<2x128xf32> attributes {dp_attr = #demo.dp<DP = 2 : 0, 1>, host_func} {
    %0:2 = "demo.buffer_cast"(%arg0) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<2x128xf32>) -> (tensor<1x128xf32>, tensor<1x128xf32>)
    %1 = "demo.softmax"(%0#0) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %2 = "demo.softmax"(%0#1) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %3 = "demo.softmax"(%1) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %4 = "demo.softmax"(%2) <{axis = 1 : i64}> : (tensor<1x128xf32>) -> tensor<1x128xf32>
    %5 = "demo.buffer_cast"(%3, %4) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<1x128xf32>, tensor<1x128xf32>) -> tensor<2x128xf32>
    return %5 : tensor<2x128xf32>
  }
}
