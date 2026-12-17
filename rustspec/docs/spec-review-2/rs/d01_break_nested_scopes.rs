struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let a = D { id: 1 }; loop { let b = D { id: 2 }; { let c = D { id: 3 }; break; } } println!("{}", 0); }
