enum E {
    A,
    B(i32),
}

fn main() {
    let x = E::B(4);
    match { x } {
        E::B(n) => println!("{}", n),
        E::A => {}
    }
    let mut i = 0;
    while { i < 3 } {
        i += 1;
    }
    println!("{}", i);
    let y = E::A;
    if let E::A = { y } {
        println!("{}", 7);
    }
    for j in { 0 }..2 {
        println!("{}", j);
    }
}
