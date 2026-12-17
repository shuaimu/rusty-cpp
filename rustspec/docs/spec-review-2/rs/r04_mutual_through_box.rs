struct A { b: Box<B> }
enum B { X(A), Y }
fn main() { let a = A { b: Box::new(B::X(A { b: Box::new(B::Y) })) }; println!("{}", 1); }
