enum E {
    A,
    B,
}

use E::*;

fn main() {
    let e = A;
    match e {
        A => println!("{}", 1),
        B => println!("{}", 2),
    }
}
