enum L { Nil, Cons(i32, Box<L>) }
fn main() { let mut cur = L::Cons(1, Box::new(L::Cons(2, Box::new(L::Nil)))); let mut t = 0;
  loop { match cur { L::Nil => break, L::Cons(v, next) => { t += v; cur = *next; } } } println!("{}", t); }
