struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D, D), W }
fn f(x: E, p: D) -> i32 { let a = D { id: 9 }; match x { E::V(m, n) => { let z = D { id: 8 }; return 1; }, E::W => 0 } }
fn main() { println!("{}", f(E::V(D { id: 1 }, D { id: 2 }), D { id: 3 })); }
