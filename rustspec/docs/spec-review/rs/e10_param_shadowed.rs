struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(x: D) { let x = D { id: 2 }; println!("{}", 0); }
fn main() { f(D { id: 1 }); }
