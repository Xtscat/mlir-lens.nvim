// -----// IR Dump After DeviceRegionFusion (device-region-fusion) //----- //
module {
  func.func @main(%arg0: f32) -> f32 {
    %0 = arith.addf %arg0, %arg0 : f32
    %1 = arith.mulf %0, %arg0 : f32
    return %1 : f32
  }
}
