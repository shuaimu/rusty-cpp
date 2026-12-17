enum E {
    A,
    B(u8),
}

fn f(e: E, stop: bool) -> u8 {
    let x: u8 = if stop { return 0 } else { 200 };
    let y = match e {
        E::A => loop {
            if x > 100 {
                return 1;
            }
        },
        E::B(n) => n,
    };
    x + y
}

fn main() {
    println!("{}", f(E::A, true));
    println!("{}", f(E::A, false));
    println!("{}", f(E::B(5), false));
}
