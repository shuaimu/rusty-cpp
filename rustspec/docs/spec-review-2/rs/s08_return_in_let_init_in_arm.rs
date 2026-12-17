struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn f(x: E) -> i32 { let a = D { id: 7 }; loop { match x { E::V(d) => { let k: i32 = if d.id > 0 { return d.id } else { 0 }; }, E::W => break } } 0 }
fn main() { println!("{}", f(E::V(D { id: 3 }))); }
