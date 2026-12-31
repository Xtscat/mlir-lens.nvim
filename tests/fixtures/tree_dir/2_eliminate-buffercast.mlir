// -----// IR Dump After EliminateBufferCast (eliminate-buffercast) //----- //
module {
  func.func @main(%arg0: f32) -> f32 {
    %0 = arith.mulf %arg0, %arg0 : f32
    return %0 : f32
  }
}
