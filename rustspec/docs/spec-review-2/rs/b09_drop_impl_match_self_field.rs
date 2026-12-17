struct S { e: E }
enum E { V(i32), W }
impl Drop for S { fn drop(&mut self) { match self.e { E::V(n) => println!("{}", n), E::W => println!("{}", 0) } } }
fn main() { let s = S { e: E::V(7) }; }
