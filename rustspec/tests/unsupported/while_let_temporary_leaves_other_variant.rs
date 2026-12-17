struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    Go(i32),
    Stop(D),
}

fn main() {
    let mut k = 0;
    while let E::Go(n) = if k < 2 { E::Go(k) } else { E::Stop(D { id: 9 }) } {
        println!("{}", n);
        k += 1;
    }
}
