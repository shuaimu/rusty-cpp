struct S {} impl Drop for S { fn drop(&mut self) {} } impl Drop for S { fn drop(&mut self) {} } fn main() {}
