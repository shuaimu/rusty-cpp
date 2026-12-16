struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn consume(d: D) {}
fn main() { let x = D { id: 1 }; consume(x); x = D { id: 2 }; }
