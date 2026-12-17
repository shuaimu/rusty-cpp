struct P {
    a: i32,
}

fn f() -> i32 {
    let x = 1;
    return x;
    x = 2;
    x
}

fn main() {
    let p = P { a: 1 };
    let b = Box::new(2);
    let mut n = 0;
    loop {
        n += 1;
        if n > 1 {
            break;
        }
        continue;
        p.a = 5;
        *b = 3;
        n -= 1;
    }
    println!("{}", p.a + *b + n + f());
}
