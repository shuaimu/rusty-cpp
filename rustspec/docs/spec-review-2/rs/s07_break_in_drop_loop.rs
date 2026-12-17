struct S { id: i32 }
impl Drop for S { fn drop(&mut self) { let mut i = 0; loop { i += 1; if i == self.id { break; } } println!("{}", i); } }
fn main() { let s = S { id: 4 }; }
