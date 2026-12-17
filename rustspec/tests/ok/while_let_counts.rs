enum E {
    Go(i32),
    Stop,
}

fn main() {
    let mut k = 0;
    while let E::Go(n) = if k < 3 { E::Go(k * 10) } else { E::Stop } {
        println!("{}", n);
        k += 1;
    }
    println!("{}", k);
}
