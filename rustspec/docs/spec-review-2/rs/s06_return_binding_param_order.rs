struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn f(y: D, x: E) -> D { match x { E::V(d) => d, E::W => D { id: 9 } } }
fn main() { let r = f(D { id: 5 }, E::V(D { id: 1 })); println!("{}", 0); }
