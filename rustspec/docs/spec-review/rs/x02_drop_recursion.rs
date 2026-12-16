struct S { a: i32 } impl Drop for S { fn drop(&mut self) { let t = S { a: 1 }; } } fn main() { let s = S { a: 0 }; }
