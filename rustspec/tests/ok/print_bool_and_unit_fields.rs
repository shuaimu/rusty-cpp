struct U {
    u: (),
    b: bool,
}

fn main() {
    let u = ();
    let v: () = u;
    let s = U { u: v, b: true };
    println!("{}", s.b);
    println!("{}", !s.b);
    println!("{}", s.b != false);
}
