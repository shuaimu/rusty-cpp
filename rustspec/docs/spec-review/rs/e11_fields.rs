struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct P { a: D, b: D, c: D }
impl Drop for P { fn drop(&mut self) { println!("{}", 0); } }
fn main() { let p = P { c: D { id: 3 }, a: D { id: 1 }, b: D { id: 2 } }; println!("{}", 9); }
