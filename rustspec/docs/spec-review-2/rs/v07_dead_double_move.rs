struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let a = D { id: 1 }; return; let b = a; let c = a; }
