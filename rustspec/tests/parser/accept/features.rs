/* A tour of the syntax: /* nested */ block comments, */
// line comments, literal suffixes and underscores, trailing commas,
// struct shorthand, parenthesized places, `-> ()`, empty statements.
struct Point {
    x: i64,
    y: i64,
}

struct Holder {
    p: Point,
    b: Box<Point>,
    flag: bool,
}

fn add(a: i64, b: i64,) -> i64 {
    a + b
}

fn unit() -> () {}

fn nothing() {
    ;
}

fn main() {
    let x: i64 = 1_000;
    let y = 5_i64;
    let small = 250u8;
    let big: u64 = 18_446_744_073_709_551_615;
    let neg: i32 = -2_147_483_648;
    let p = Point { x, y, };
    let mut h = Holder { p: p, b: Box::new(Point { y: -1, x: -2 }), flag: !true, };
    (h).p.x = (h.p).x + 1;
    (*h.b).y = h.b.y * -3;
    *h.b = Point { x: 0, y: 0 };
    h.flag = h.p.x > h.b.x && !(h.p.y < 0) || false;
    unit();
    nothing();;
    println!("{}", add(h.p.x, h.p.y,),);
    println!("{}", h.b.x);
    println!("{}", h.flag);
    println!("{}", small / 2u8);
    println!("{}", big - 1);
    println!("{}", neg + 1);
    println!("{}", x % 7 * -y);
    let u: () = ();
    let v = u;
    let mut k = 0;
    k = { k = 3; k + 1 };
    println!("{}", k);
}
