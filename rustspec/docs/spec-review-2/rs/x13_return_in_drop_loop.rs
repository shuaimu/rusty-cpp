struct S { id: i32 }
impl Drop for S { fn drop(&mut self) { let mut i = 0; loop { i += 1; if i == self.id { println!("{}", i); return; } } } }
fn main() { let s = S { id: 3 }; }
