struct S { id: i32 }
impl Drop for S { fn drop(&mut self) { if self.id > 0 { println!("{}", 1); return; } println!("{}", 2); } }
fn main() { let a = S { id: 0 }; let b = S { id: 5 }; }
