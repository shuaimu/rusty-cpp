struct P {
    a: i32,
    b: Box<u8>,
}

fn main() {
    let mut p = P { a: 20, b: Box::new(200) };
    p.a -= 3;
    p.a *= 2;
    p.a /= 3;
    p.a %= 7;
    *p.b += 50;
    println!("{}", p.a);
    println!("{}", *p.b);
}
