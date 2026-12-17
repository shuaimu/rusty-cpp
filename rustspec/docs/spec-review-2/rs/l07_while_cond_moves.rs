struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn take(d: D) -> bool { false }
fn main() { let x = D { id: 1 }; while take(x) {} }
