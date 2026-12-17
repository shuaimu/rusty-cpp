struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(i32, D), W }
fn take(e: E) {}
fn main() { let x = E::V(5, D { id: 1 }); match x { E::V(n, _) => { take(x); println!("{}", n); }, E::W => {} } println!("{}", 9); }
