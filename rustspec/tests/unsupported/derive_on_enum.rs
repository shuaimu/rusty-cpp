#[derive(Clone, Copy)]
enum E {
    A,
    B,
}

fn main() {
    let e = E::A;
    let f = e;
    let g = e;
    println!("{}", 1);
}
