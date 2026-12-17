enum L { Nil, Cons(i32, Box<L>) }
fn sum(l: L) -> i32 { match l { L::Nil => 0, L::Cons(v, rest) => v + sum(*rest) } }
fn main() { println!("{}", sum(L::Cons(1, Box::new(L::Cons(2, Box::new(L::Nil)))))); }
