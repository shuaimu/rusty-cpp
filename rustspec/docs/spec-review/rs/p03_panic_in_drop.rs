struct S { a: u8 } impl Drop for S { fn drop(&mut self) { println!("{}", 1); let y = self.a + 1; println!("{}", y); } }
fn main() { let s = S { a: 255 }; let t = S { a: 3 }; }
