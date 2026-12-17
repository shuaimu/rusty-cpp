struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W(D) }
fn f(x: E) { match x { E::V(d) => println!("{}", 0), E::W(_) => println!("{}", 1) } println!("{}", 2); }
fn main() { f(E::V(D { id: 5 })); f(E::W(D { id: 6 })); }
