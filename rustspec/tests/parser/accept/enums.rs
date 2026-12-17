// Enums in the milestone 2 subset: variants with and without fields, `match`
// on a variable, on a box, on a value and on an integer, `if let` with
// `else if let`, `while let`, and an enum that owns a value with a `Drop` impl.
enum Shape {
    Dot,
    Line(i64),
    Rect(i64, i64),
}

enum List {
    Nil,
    Cons(i64, Box<List>),
}

struct Noisy {
    id: i64,
}

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum Holder {
    Empty,
    Full(Noisy),
}

fn area(s: Shape) -> i64 {
    match s {
        Shape::Dot => 0,
        Shape::Line(n) => n,
        Shape::Rect(w, h) => w * h,
    }
}

fn build(n: i64) -> List {
    if n == 0 { List::Nil } else { List::Cons(n, Box::new(build(n - 1))) }
}

fn sum(l: List) -> i64 {
    match l {
        List::Nil => 0,
        List::Cons(x, rest) => x + sum(*rest),
    }
}

fn first(l: List) -> i64 {
    if let List::Cons(x, _) = l { x } else { -1 }
}

fn classify(n: i64) -> i64 {
    match n {
        0 => 100,
        -1 => 200,
        5 => { 500 }
        _ => n * 2,
    }
}

fn pick(k: i64) -> Shape {
    if k > 0 { Shape::Line(k) } else { Shape::Dot }
}

fn count_down(n: i64) -> i64 {
    let mut k = n;
    let mut steps: i64 = 0;
    while let Shape::Line(v) = pick(k) {
        steps += v;
        k -= 1;
    }
    steps
}

fn kind(s: Shape) -> i64 {
    if let Shape::Dot = s {
        1
    } else if let Shape::Line(_) = s {
        2
    } else {
        3
    }
}

fn unbox_match() -> i64 {
    let b = Box::new(Shape::Rect(3, 4));
    match *b {
        Shape::Rect(w, h) => w + h,
        _ => 0,
    }
}

fn holder_demo() {
    let h = Holder::Full(Noisy { id: 7 });
    let e = Holder::Empty;
    match h {
        Holder::Full(n) => println!("{}", n.id + 100),
        Holder::Empty => println!("{}", 0),
    }
    println!("{}", 1);
}

fn main() {
    println!("{}", area(Shape::Dot));
    println!("{}", area(Shape::Line(5)));
    println!("{}", area(Shape::Rect(3, 4)));
    println!("{}", sum(build(4)));
    println!("{}", first(build(3)));
    println!("{}", first(List::Nil));
    println!("{}", classify(0));
    println!("{}", classify(-1));
    println!("{}", classify(5));
    println!("{}", classify(21));
    println!("{}", count_down(4));
    holder_demo();
    println!("{}", unbox_match());
    println!("{}", kind(Shape::Dot));
    println!("{}", kind(Shape::Line(1)));
    println!("{}", kind(Shape::Rect(1, 1)));
    let s = Shape::Line(9);
    let t = match s { Shape::Line(n) => n, _ => 0 };
    println!("{}", t);
}
