struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct E {}
impl Drop for E { fn drop(&mut self) { println!("{}", 42); } }
fn main() { let e = E {}; E {}; println!("{}", 0); }
