enum List {
    Nil,
    Cons(i32, Box<List>),
}

fn build(n: i32) -> List {
    if n == 0 {
        List::Nil
    } else {
        List::Cons(n, Box::new(build(n - 1)))
    }
}

fn sum(l: List) -> i32 {
    match l {
        List::Nil => 0,
        List::Cons(x, rest) => x + sum(*rest),
    }
}

fn main() {
    println!("{}", sum(build(10)));
}
